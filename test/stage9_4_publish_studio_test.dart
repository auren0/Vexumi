import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/export_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/dialogs/export_dialog.dart';
import 'package:vexumi/ui/widgets/dialogs/publish_media_preview.dart';
import 'package:vexumi/ui/widgets/dialogs/publishing_center_dialog.dart';
import 'package:vexumi/ui/widgets/dialogs/vertical_video_studio.dart';

import 'publish_mp4_fixture.dart';

const _youtube = PublishDestination.youtubeVideo;
const _tiktok = PublishDestination.tiktok;
const _project = VideoProject(id: 'source-project', name: 'Source project');

PublishDraft _draft(String file, {VerifiedPublishMedia? media}) => PublishDraft(
  id: 'draft-1',
  name: 'First draft',
  sourceProjectId: _project.id,
  createdAt: DateTime.utc(2026, 11, 26),
  updatedAt: DateTime.utc(2026, 11, 27),
  filePath: file,
  destinations: const {_youtube, _tiktok},
  accountIds: const {_youtube: 'channel-21'},
  preparation: media == null
      ? PublishPreparation.unverified
      : PublishPreparation.verified,
  media: media,
);

Map<String, dynamic> _jsonRoundTrip(Object value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

Future<Map<String, dynamic>> _ffprobe(File file) async {
  final result = await Process.run(mediaTool('ffprobe'), [
    '-v',
    'error',
    '-show_streams',
    '-show_format',
    '-of',
    'json',
    file.path,
  ]);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return jsonDecode(result.stdout as String) as Map<String, dynamic>;
}

void main() {
  late Directory fixtures;
  late File withAudio;
  late File silent;

  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp(
      'vexumi-stage941-fixtures-',
    );
    withAudio = File(p.join(fixtures.path, 'fractional.mp4'));
    silent = File(p.join(fixtures.path, 'silent.mp4'));
    await Future.wait([
      createPublishMp4(withAudio, fastStart: true),
      createPublishMp4(
        silent,
        resolution: '180x320',
        rate: '24000/1001',
        audio: false,
      ),
    ]);
  });

  tearDownAll(() async => fixtures.delete(recursive: true));

  test(
    'FFI matches ffprobe for coded MP4, exact fractional FPS and audio streams',
    () async {
      final measured = await VerifiedPublishMedia.probe(withAudio.path);
      final oracle = await _ffprobe(withAudio);
      final [video as Map, audio as Map] = oracle['streams'] as List;
      final format = oracle['format'] as Map;
      expect(format['format_name'], contains('mp4'));
      expect(measured.container, 'mp4');
      expect(measured.hasVideo, isTrue);
      expect(measured.hasAudio, isTrue);
      expect(measured.width, video['width']);
      expect(measured.height, video['height']);
      expect(measured.videoCodec, video['codec_name']);
      expect(measured.audioCodec, audio['codec_name']);
      expect('${measured.fpsNum}/${measured.fpsDen}', '30000/1001');
      expect('${measured.fpsNum}/${measured.fpsDen}', video['avg_frame_rate']);
      expect(measured.aspectRatio, video['display_aspect_ratio']);
      expect(measured.channels, audio['channels']);
      expect(measured.sampleRate, int.parse(audio['sample_rate'] as String));
      expect(measured.fingerprint.size, int.parse(format['size'] as String));
      int us(Object? seconds) =>
          (double.parse(seconds as String) * 1000000).round();
      expect(measured.videoDurationUs, closeTo(us(video['duration']), 1));
      expect(measured.audioDurationUs, closeTo(us(audio['duration']), 1));
      expect(measured.containerDurationUs, closeTo(us(format['duration']), 1));
    },
  );

  test('probes a silent vertical file and reads rotation separately', () async {
    final measured = await VerifiedPublishMedia.probe(silent.path);
    expect((measured.width, measured.height), (180, 320));
    expect(measured.hasAudio, isFalse);
    expect([
      measured.audioCodec,
      measured.channels,
      measured.audioDurationUs,
      measured.sampleRate,
    ], everyElement(isNull));
    expect('${measured.fpsNum}/${measured.fpsDen}', '24000/1001');
    final rotated = File(p.join(fixtures.path, 'rotated.mp4'));
    final result = await Process.run(mediaTool('ffmpeg'), [
      '-v',
      'error',
      '-y',
      '-display_rotation',
      '90',
      '-i',
      silent.path,
      '-c',
      'copy',
      rotated.path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final oracle = await _ffprobe(rotated);
    final stream = (oracle['streams'] as List).first as Map;
    final rotation = (stream['side_data_list'] as List).first as Map;
    final rotatedMedia = await VerifiedPublishMedia.probe(rotated.path);
    expect(rotatedMedia.rotation, closeTo(rotation['rotation'] as num, 0.01));
    expect((rotatedMedia.displayWidth, rotatedMedia.displayHeight), (320, 180));
  });

  test(
    'rejects missing, empty, truncated and renamed unsupported files',
    () async {
      final empty = File(p.join(fixtures.path, 'empty.mp4'))..createSync();
      final broken = File(p.join(fixtures.path, 'truncated.mp4'))
        ..writeAsBytesSync(
          withAudio.readAsBytesSync().sublist(0, withAudio.lengthSync() - 64),
        );
      final renamed = File(p.join(fixtures.path, 'not-mp4.mp4'))
        ..writeAsStringSync('ftypisom' * 12);
      final missing = File(p.join(fixtures.path, 'missing.mp4'));
      for (final file in [empty, broken, renamed, missing]) {
        await expectLater(
          VerifiedPublishMedia.probe(file.path),
          throwsA(anyOf(isA<FormatException>(), isA<FileSystemException>())),
        );
      }
    },
  );

  test(
    'stage one measures the file and explicit confirmation rejects replacement',
    () async {
      final cache = SqliteCacheService();
      final local = await Directory.systemTemp.createTemp(
        'vexumi-stage941-upload-',
      );
      await cache.init(overrideDirectory: local.path);
      final container = ProviderContainer(
        overrides: [sqliteCacheProvider.overrideWithValue(cache)],
      );
      addTearDown(() async {
        container.dispose();
        cache.dispose();
        await local.delete(recursive: true);
      });
      final file = await withAudio.copy(p.join(local.path, 'replacement.mp4'));
      final notifier = container.read(platformIntegrationsProvider.notifier);
      final result = await notifier.prepareAndVerifyExportForPublish(
        draft: const PublishMetadataDraft(
          title: 'Synthetic',
          description: '',
          hashtags: [],
          destination: PublishDestination.localFile,
        ),
        projectOverride: _project,
        exportedPath: file.path,
        isRu: false,
      );
      expect(result?.isValid, isTrue);
      expect((result!.width, result.height), (320, 180));
      expect(result.width, isNot(_project.width));
      final modified = await file.lastModified();
      final bytes = await file.readAsBytes();
      bytes[15] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      await file.setLastModified(modified);
      expect(await file.lastModified(), modified);
      expect(await result.media!.matchesFile(file.path), isFalse);
      final rejected = await notifier.confirmAndUploadVerifiedExport(
        isRu: false,
      );
      expect(rejected.success, isFalse);
      expect(rejected.errorMessage, contains('changed'));
      expect(
        container.read(platformIntegrationsProvider).verifiedExportArtifact,
        isNull,
      );
    },
  );

  test('versioned models keep intentional blanks, hashtags and account identifiers', () async {
    final media = await VerifiedPublishMedia.probe(withAudio.path);
    final metadata = const PublishMetadata()
        .withField(PublishField.title, 'Common')
        .withField(PublishField.description, 'Description')
        .withField(PublishField.title, '', _youtube)
        .withField(PublishField.title, 'TikTok title', _tiktok)
        .withField(PublishField.hashtags, '#Video #Film')
        .withField(PublishField.hashtags, '#Teaser', _tiktok)
        .withField(PublishField.tags, 'edited video, highlight');
    final attempt = PublishAttempt(
      id: 'attempt',
      destination: _youtube,
      startedAt: DateTime.utc(2026),
      outcome: PublishAttemptOutcome.failed,
    );
    final original = _draft(
      withAudio.path,
      media: media,
    ).copyWith(metadata: metadata, attempts: [attempt]);
    final restored = PublishDraft.fromJson(_jsonRoundTrip(original.toJson()));
    expect(restored.toJson(), original.toJson());
    expect(restored.accountIds[_youtube], 'channel-21');
    final edited = restored.metadata.withField(
      PublishField.title,
      'Changed common',
    );
    expect(edited.value(PublishField.title, _youtube), '');
    expect(edited.value(PublishField.title, _tiktok), 'TikTok title');
    expect(edited.value(PublishField.description, _tiktok), 'Description');
    expect(
      edited
          .withField(PublishField.title, null, _youtube)
          .value(PublishField.title, _youtube),
      'Changed common',
    );
    expect(edited.value(PublishField.hashtags, _tiktok), '#Teaser');
    expect(
      normalizePublishHashtags('   #Video, #Film\nvideo; #film \t #тест   '),
      ['#Video', '#Film', '#тест'],
    );
    expect(
      () => PublishDraft.fromJson({...original.toJson(), 'schemaVersion': 99}),
      throwsFormatException,
    );
  });

  test(
    'SQLite migrates an existing database and persists drafts and templates',
    () async {
      final folder = await Directory.systemTemp.createTemp(
        'vexumi-stage941-migration-',
      );
      addTearDown(() => folder.delete(recursive: true));
      final root = Directory(p.join(folder.path, 'vexumi_data'))..createSync();
      final legacy = sqlite3.open(p.join(root.path, 'vexumi_cache.db'));
      legacy.execute(
        "CREATE TABLE app_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO app_settings VALUES ('legacy', 'preserved')",
      );
      legacy.close();
      final cache = SqliteCacheService();
      await cache.init(overrideDirectory: folder.path);
      final draft = _draft(withAudio.path);
      final metadata = draft.metadata
          .withField(PublishField.title, 'Common')
          .withField(PublishField.title, '', _youtube);
      cache.savePublishDraft(draft);
      cache.savePublishDraft(
        draft.copyWith(id: 'newer', updatedAt: DateTime.utc(2026, 11, 28)),
      );
      cache.savePublishTemplate(
        MetadataTemplate(
          id: 'template',
          name: 'Named',
          metadata: metadata,
          updatedAt: draft.updatedAt,
        ),
      );
      cache.dispose();
      final reopened = SqliteCacheService();
      await reopened.init(overrideDirectory: folder.path);
      addTearDown(reopened.dispose);
      expect(reopened.getSetting('legacy'), 'preserved');
      expect(reopened.getPublishDrafts().map((e) => e.id), ['newer', draft.id]);
      expect(
        reopened.getPublishTemplates().single.metadata.value(
          PublishField.title,
          _youtube,
        ),
        '',
      );
      reopened.deletePublishDraft(draft.id);
      expect(withAudio.existsSync(), isTrue);
      expect(reopened.getPublishDrafts().single.id, 'newer');
    },
  );

  group('Publish Studio widgets', () {
    late Directory local;
    late SqliteCacheService cache;
    late ProviderContainer container;

    setUp(() async {
      local = await Directory.systemTemp.createTemp('vexumi-publish-widgets-');
      cache = SqliteCacheService();
      await cache.init(overrideDirectory: local.path);
      container = ProviderContainer(
        overrides: [sqliteCacheProvider.overrideWithValue(cache)],
      );
      container.read(settingsProvider.notifier)
        ..setLanguage(AppLanguage.en)
        ..setAutosaveEnabled(false);
    });

    tearDown(() async {
      container.dispose();
      cache.dispose();
      await local.delete(recursive: true);
    });

    Future<void> open(
      WidgetTester tester,
      AppThemeMode theme, {
      bool vertical = false,
    }) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildVexumiTheme(themeMode: theme),
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () => vertical
                      ? showVerticalVideoStudio(context, ref)
                      : showDialog<void>(
                          context: context,
                          builder: (_) => PublishingCenterDialog(
                            project: _project,
                            exportedPath: withAudio.path,
                          ),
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

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    testWidgets(
      'all themes preserve narrow layout, semantics and keyboard navigation',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(395, 610));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final semantics = tester.ensureSemantics();
        try {
          for (final theme in AppThemeMode.values) {
            await open(tester, theme);
            expect(find.bySemanticsLabel('Exported media'), findsOneWidget);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            expect(FocusManager.instance.primaryFocus, isNotNull);
            final tiktok = find.widgetWithText(FilterChip, 'TikTok');
            await tap(tester, tiktok);
            await tap(tester, find.widgetWithText(ChoiceChip, 'TikTok'));
            expect(find.text('Inherited'), findsWidgets);
            expect(tester.takeException(), isNull, reason: theme.name);
            await tap(tester, find.byTooltip('Close'));
          }
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'metadata overrides, hashtags, templates and same-file reopening',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1250, 850));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await open(tester, AppThemeMode.dark);
        await tap(tester, find.widgetWithText(FilterChip, 'YouTube'));
        await tap(tester, find.widgetWithText(ChoiceChip, 'YouTube'));
        final title = find.widgetWithText(TextFormField, 'Title');
        await tester.ensureVisible(title);
        await tester.enterText(title, '');
        await tester.pumpAndSettle();
        expect(find.text('Override · empty'), findsOneWidget);
        await tap(tester, find.text('Use common value'));
        expect(find.text('Source project'), findsOneWidget);
        final hashtags = find.widgetWithText(TextField, 'Add hashtags');
        await tester.ensureVisible(hashtags);
        await tester.enterText(hashtags, '#New #new #Other');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(InputChip, '#New'), findsOneWidget);
        expect(find.widgetWithText(InputChip, '#Other'), findsOneWidget);
        await tap(tester, find.text('Templates'));
        await tap(tester, find.text('Save current metadata'));
        await tester.enterText(find.byType(TextFormField).last, 'My metadata');
        await tap(tester, find.text('Save'));
        expect(cache.getPublishTemplates().single.name, 'My metadata');

        Future<void> templateAction(String name, String action) async {
          await tap(tester, find.text('Templates'));
          final row = find.widgetWithText(ListTile, name);
          await tap(
            tester,
            find.descendant(of: row, matching: find.byTooltip('Actions')),
          );
          await tap(tester, find.text(action));
        }

        await templateAction('My metadata', 'Rename');
        await tester.enterText(
          find.byType(TextFormField).last,
          'Renamed template',
        );
        await tap(tester, find.text('Save'));
        expect(cache.getPublishTemplates().single.name, 'Renamed template');

        await templateAction('Renamed template', 'Duplicate');
        await tap(tester, find.text('Save'));
        expect(
          cache.getPublishTemplates().map((entry) => entry.name),
          unorderedEquals(['Renamed template', 'Renamed template (copy)']),
        );

        await templateAction('Renamed template (copy)', 'Delete');
        await tap(tester, find.text('Delete'));
        expect(cache.getPublishTemplates().single.name, 'Renamed template');

        await tester.enterText(title, 'Temporary override');
        await tap(tester, find.text('Templates'));
        await tap(tester, find.widgetWithText(ListTile, 'Renamed template'));
        await tap(tester, find.text('Apply'));
        expect(find.text('Source project'), findsOneWidget);
        await tap(tester, find.text('Save draft'));
        final stored = cache.getPublishDrafts().single;
        expect(
          stored.metadata.value(PublishField.hashtags, _youtube),
          contains('#New'),
        );
        await tap(tester, find.text('Drafts'));
        await tester.tap(find.widgetWithText(ListTile, stored.name));
        await tester.pump(const Duration(milliseconds: 300));
        for (
          var i = 0;
          i < 40 && find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(find.text('fractional.mp4'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tap(tester, find.byTooltip('Close'));
      },
    );

    testWidgets(
      'Vertical Video Studio hands the actual exported MP4 to the single Publish Studio',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1300, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final projectNotifier = container.read(projectProvider.notifier);
        projectNotifier.newProject(name: 'Local vertical QA', asDraft: true);
        final original = container
            .read(projectProvider)
            .project
            .copyWith(
              updatedAtIso: '2026-11-27T12:00:00Z',
              assets: [
                MediaAsset(
                  id: 'media',
                  name: 'Fixture',
                  filePath: withAudio.path,
                  type: MediaAssetType.video,
                  durationUs: 400000,
                  width: 320,
                  height: 180,
                  hasVideo: true,
                  hasAudio: true,
                ),
              ],
              clips: const [
                TimelineClip(
                  id: 'clip',
                  trackId: 'v1',
                  kind: ClipKind.video,
                  name: 'Fixture',
                  assetId: 'media',
                  timelineStartUs: 0,
                  durationUs: 400000,
                  maxSourceDurationUs: 400000,
                ),
              ],
            );
        projectNotifier.applyProjectReplacement(
          original,
          label: 'Load fixture',
        );
        container.read(playbackProvider.notifier).selectClip('clip');
        await open(tester, AppThemeMode.dark, vertical: true);
        await tap(tester, find.text('Export & publish'));
        final output = p.join(local.path, 'vertical-result.mp4');
        await tester.enterText(
          find
              .descendant(
                of: find.byType(ExportDialog),
                matching: find.byType(TextField),
              )
              .first,
          output,
        );
        await tester.tap(find.text('Start Export'));
        await tester.runAsync(() async {
          final until = DateTime.now().add(const Duration(seconds: 15));
          while (!container.read(exportProvider).isCompleted &&
              !container.read(exportProvider).isFailed &&
              DateTime.now().isBefore(until)) {
            await tester.pump(const Duration(milliseconds: 40));
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
        });
        expect(
          container.read(exportProvider).isCompleted,
          isTrue,
          reason: container.read(exportProvider).errorMessage,
        );
        await tap(
          tester,
          find.descendant(
            of: find.byType(ExportDialog),
            matching: find.text('Close'),
          ),
        );
        expect(find.byType(PublishingCenterDialog), findsOneWidget);
        expect(find.text('vertical-result.mp4'), findsOneWidget);
        final before = container.read(projectProvider);
        final playback = container.read(playbackProvider.notifier);
        playback.seekUs(120000);
        final playhead = playback.playheadUs.value;
        final monitor = container.read(settingsProvider).monitorVolume;
        await tester.runAsync(() async {
          await tester.tap(find.text('Verify file'));
          final until = DateTime.now().add(const Duration(seconds: 8));
          while (find.byType(PublishMediaPreview).evaluate().isEmpty &&
              DateTime.now().isBefore(until)) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            await tester.pump();
          }
        });
        await tester.pumpAndSettle();
        final preview = tester.widget<PublishMediaPreview>(
          find.byType(PublishMediaPreview),
        );
        expect(preview.path, output);
        expect((preview.media.width, preview.media.height), (1080, 1920));
        expect(
          container.read(projectProvider).project.toJson(),
          before.project.toJson(),
        );
        final after = container.read(projectProvider);
        expect(
          (after.isDirty, after.canUndo, after.canRedo),
          (before.isDirty, before.canUndo, before.canRedo),
        );
        expect(container.read(settingsProvider).monitorVolume, monitor);
        expect(playback.playheadUs.value, playhead);
        expect(container.read(playbackProvider).isPlaying, isFalse);
        expect(File(output).existsSync(), isTrue);
        expect(tester.takeException(), isNull);
        await tap(
          tester,
          find.descendant(
            of: find.byType(PublishingCenterDialog),
            matching: find.byTooltip('Close'),
          ),
        );
      },
    );
  });
}
