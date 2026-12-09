import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/domain/models/vertical_video.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/dialogs/vertical_video_studio.dart';

const _asset = MediaAsset(
  id: 'video',
  name: 'Synthetic game and webcam',
  filePath: 'synthetic-video.mp4',
  type: MediaAssetType.video,
  durationUs: 10000000,
  width: 1920,
  height: 1080,
  hasVideo: true,
  hasAudio: true,
);

final _sourceClip = TimelineClip(
  id: 'original-video',
  trackId: 'v1',
  kind: ClipKind.video,
  name: _asset.name,
  assetId: _asset.id,
  timelineStartUs: 2000000,
  durationUs: 4000000,
  sourceInUs: 1000000,
  speed: 1.25,
  transform: ClipTransform(
    posXTrack: KeyframeTrack(
      keyframes: const [
        KeyframePoint(id: 'start', offsetUs: 0, value: 0),
        KeyframePoint(id: 'end', offsetUs: 4000000, value: 0.8),
      ],
    ),
  ),
);

VideoProject _original() =>
    VideoProject.createDefault(
      id: 'original',
      name: 'Original project',
    ).copyWith(
      assets: [_asset],
      clips: [_sourceClip],
      markers: const [
        TimelineMarker(id: 'start', positionUs: 1900000),
        TimelineMarker(id: 'point', positionUs: 3500000),
      ],
      masterVolume: 0.5,
      updatedAtIso: '2026-11-26T12:00:00',
    );

VideoProject _variant(VideoProject original, String id) =>
    VerticalVideoSource(_asset, clip: _sourceClip).compose(
      original: original,
      id: id,
      name: 'Vertical variant',
      output: const Size(1080, 1920),
      inUs: 1000000,
      outUs: 3000000,
      main: const Rect.fromLTWH(0.05, 0.1, 0.65, 0.8),
      webcam: const Rect.fromLTWH(0.76, 0.05, 0.20, 0.25),
      layout: VerticalLayoutPreset.webcamTop.layout.copyWith(
        blur: true,
        backgroundArgb: 0xFF123456,
      ),
    );

class _RecordedRepository extends ProjectRepository {
  _RecordedRepository(super.cache);

  final files = <String, VideoProject>{};
  final recovery = <String, VideoProject>{};

  @override
  Future<VideoProject> saveProject(VideoProject project, String path) async {
    final saved = project.copyWith(filePath: path);
    files[path] = saved;
    return saved;
  }

  @override
  Future<void> writeAutosave(VideoProject project) async {
    recovery[project.id] = project;
  }

  @override
  Future<void> clearRecoveryFor(String id) async {
    recovery.remove(id);
  }
}

void main() {
  test('maps source frames through letterbox and pillarbox', () {
    expect(
      videoFrameRect(const Size(400, 400), const Size(1920, 1080)),
      const Rect.fromLTWH(0, 87.5, 400, 225),
    );
    expect(
      videoFrameRect(const Size(400, 400), const Size(1080, 1920)),
      const Rect.fromLTWH(87.5, 0, 225, 400),
    );
    final resized = videoFrameRect(
      const Size(800, 400),
      const Size(1080, 1920),
    );
    expect(resized.size, const Size(225, 400));
    expect(resized.center, const Offset(400, 200));
  });

  test('moves and resizes all edges inside the oriented source frame', () {
    const initial = Rect.fromLTWH(0.25, 0.25, 0.5, 0.25);
    final moved = dragVideoRegion(initial, const Offset(0.9, -0.9));
    expect(moved, const Rect.fromLTWH(0.5, 0, 0.5, 0.25));
    for (final horizontal in [-1, 0, 1]) {
      for (final vertical in [-1, 0, 1]) {
        final rect = dragVideoRegion(
          initial,
          Offset(horizontal * 2.0, vertical * 2.0),
          horizontal: horizontal,
          vertical: vertical,
          lockAspect: true,
        );
        expect(rect.width / rect.height, closeTo(2, 1e-9));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(1 + 1e-9));
        expect(rect.bottom, lessThanOrEqualTo(1 + 1e-9));
      }
    }
    final tiny = dragVideoRegion(
      initial,
      const Offset(-2, -2),
      horizontal: 1,
      vertical: 1,
    );
    expect(tiny.width, closeTo(minimumVideoRegion, 1e-9));
    expect(tiny.height, closeTo(minimumVideoRegion, 1e-9));
  });

  test('all eight layout presets have valid placement and round-trip', () {
    expect(VerticalLayoutPreset.values, hasLength(8));
    for (final preset in VerticalLayoutPreset.values) {
      final layout = preset.layout.copyWith(
        padding: 0.04,
        backgroundArgb: 0xFF123456,
      );
      final restored = VerticalLayout.fromJson(
        jsonDecode(jsonEncode(layout.toJson())),
      );
      expect(restored.toJson(), layout.toJson(), reason: preset.name);
      expect(restored.placement(camera: false).rect.width, greaterThan(0));
      expect(restored.placement(camera: true).rect.height, greaterThan(0));
    }
  });

  test(
    'copies a timed range with independent visual layers and stable IDs',
    () {
      final original = _original();
      final snapshot = jsonEncode(original.toJson());
      final variant = _variant(original, 'variant');
      final restored = VideoProject.fromJson(
        jsonDecode(jsonEncode(variant.toJson())),
      );
      final main = restored.clipById('variant-main')!;
      final webcam = restored.clipById('variant-webcam')!;
      final background = restored.clipById('variant-background')!;
      expect(restored.id, isNot(original.id));
      expect(restored.assets.single.filePath, _asset.filePath);
      expect(restored.totalDurationUs, 2000000);
      expect(restored.markers.single.positionUs, 500000);
      expect(restored.masterVolume, 0.5);
      expect(restored.backgroundArgb, 0xFF123456);
      expect(main.sourceInUs, 2250000);
      expect(webcam.sourceInUs, main.sourceInUs);
      expect(main.transform.evaluateAt(0).posX, closeTo(0.2, 1e-9));
      expect(main.transform.evaluateAt(2000000).posX, closeTo(0.6, 1e-9));
      expect(main.crop.sourceRect, isNot(webcam.crop.sourceRect));
      expect(main.placement!.rect, isNot(webcam.placement!.rect));
      expect(
        restored.clips.where((clip) => !clip.videoOnly).single.id,
        main.id,
      );
      expect(background.effects.blurRadius, 30);
      expect(jsonEncode(original.toJson()), snapshot);
    },
  );

  group('Studio workspace', () {
    late Directory directory;
    late SqliteCacheService cache;
    late _RecordedRepository repo;
    late ProviderContainer container;
    late ProjectNotifier project;

    setUp(() async {
      directory = Directory.systemTemp.createTempSync('vexumi-stage9_3-');
      cache = SqliteCacheService();
      await cache.init(overrideDirectory: directory.path);
      repo = _RecordedRepository(cache);
      container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider.overrideWithValue(repo),
        ],
      );
      project = container.read(projectProvider.notifier);
      project.newProject(name: 'Original project', asDraft: true);
      project.applyProjectReplacement(
        container
            .read(projectProvider)
            .project
            .copyWith(assets: [_asset], clips: [_sourceClip]),
        label: 'Add source',
      );
      container.read(settingsProvider.notifier)
        ..setLanguage(AppLanguage.en)
        ..setAutosaveSeconds(15);
    });

    tearDown(() {
      container.dispose();
      cache.dispose();
      directory.deleteSync(recursive: true);
    });

    Future<void> open(WidgetTester tester, AppThemeMode mode) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildVexumiTheme(themeMode: mode),
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () => showVerticalVideoStudio(
                    context,
                    ref,
                    clip: _sourceClip,
                    inUs: 1000000,
                    outUs: 3000000,
                    layoutPreset: VerticalLayoutPreset.pictureInPicture,
                  ),
                  child: const Text('Open studio'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open studio'));
      await tester.pumpAndSettle();
    }

    testWidgets('stays accessible in narrow windows in all eight themes', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(440, 650));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final semantics = tester.ensureSemantics();
      try {
        for (final theme in AppThemeMode.values) {
          await open(tester, theme);
          expect(find.text('Vertical Video Studio'), findsOneWidget);
          expect(find.byTooltip('Close'), findsOneWidget);
          expect(find.text('Continue editing'), findsOneWidget);
          await tester.ensureVisible(find.text('Main video'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: theme.name);
          await tester.tap(find.byTooltip('Close'));
          await tester.pumpAndSettle();
        }
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('saves, renames and removes a user layout preset', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1240, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await open(tester, AppThemeMode.values.first);
      await tester.tap(find.text('Save preset'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Name'),
        'Gameplay layout',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        jsonDecode(cache.getSetting('vertical_layout_presets')!),
        contains('Gameplay layout'),
      );

      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Name'),
        'Webcam layout',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final renamed = jsonDecode(cache.getSetting('vertical_layout_presets')!);
      expect(renamed, contains('Webcam layout'));
      expect(renamed, isNot(contains('Gameplay layout')));
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(jsonDecode(cache.getSetting('vertical_layout_presets')!), isEmpty);
    });

    testWidgets('continues editing a separate project with undo and autosave', (
      tester,
    ) async {
      final original = container.read(projectProvider).project;
      final originalPath = p.join(directory.path, 'original.vxproj');
      expect(await project.saveProject(saveAsPath: originalPath), isTrue);
      await open(tester, AppThemeMode.values.first);
      await tester.tap(find.text('Continue editing'));
      await tester.pumpAndSettle();
      final derived = container.read(projectProvider).project;
      expect(derived.id, isNot(original.id));
      expect(derived.filePath, isNot(originalPath));
      expect(derived.clips, hasLength(2));
      final main = derived.clipById('${derived.id}-main')!;
      final cropped = main.copyWith(crop: const ClipCrop(left: 0.7));
      project.updateClip(cropped);
      expect(
        container.read(projectProvider).project.clipById(main.id)!.crop.left,
        0.7,
      );
      project.undo();
      expect(
        container.read(projectProvider).project.clipById(main.id)!.crop.left,
        main.crop.left,
      );
      project.redo();
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(repo.files[originalPath]!.clips.single.id, _sourceClip.id);
      expect(repo.files[derived.filePath]!.clipById(main.id)!.crop.left, 0.7);
      expect(container.read(projectProvider).isDirty, isFalse);
    });
  });
}
