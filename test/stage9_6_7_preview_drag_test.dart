import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/preview/video_preview_pane.dart';

class _TrackingEngine extends EngineController {
  _TrackingEngine()
      : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  int fullSyncCalls = 0;
  int transformPreviewCalls = 0;
  ClipTransform? lastTransform;
  String? lastTransformClipId;

  @override
  bool get isNativeReady => true;

  @override
  int get textureId => -1;

  @override
  void setAudioGain(double gain, {bool monitor = false}) {}

  @override
  bool syncTimelineJson(String timelineJson) {
    fullSyncCalls++;
    return true;
  }

  @override
  bool previewClipTransform(String clipId, ClipTransform transform) {
    transformPreviewCalls++;
    lastTransformClipId = clipId;
    lastTransform = transform;
    return true;
  }

  @override
  void dispose() {}
}

class _SettledWatcher extends ConsumerWidget {
  const _SettledWatcher({required this.onBuild});

  final VoidCallback onBuild;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    onBuild();
    final p = ref
        .watch(projectProvider
            .select(ref.read(projectProvider.notifier).settledState))
        .project;
    return SizedBox(key: ValueKey('clips-${p.clips.length}'));
  }
}

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _TrackingEngine engine;
  late ProviderContainer container;
  late ProjectNotifier project;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-drag-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    cache.saveSetting('autosave_enabled', 'false');
    engine = _TrackingEngine();
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    container.read(settingsProvider);
    project = container.read(projectProvider.notifier);
    project.newProject(asDraft: true);
    project.updateProjectSettings(
      name: 'DragPerf',
      width: 1920,
      height: 1080,
      fps: const FrameRate(60, 1),
    );
  });

  tearDown(() {
    container.dispose();
    engine.dispose();
    cache.dispose();
    directory.deleteSync(recursive: true);
  });

  TimelineClip selectedClip() => container
      .read(projectProvider)
      .project
      .clipById(container.read(playbackProvider).selectedClipId)!;

  Future<void> pumpPreview(
    WidgetTester tester, {
    VoidCallback? onSettledBuild,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(),
          home: Scaffold(
            body: Stack(
              children: [
                const VideoPreviewPane(),
                if (onSettledBuild != null)
                  _SettledWatcher(onBuild: onSettledBuild),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets(
    'preview drag coalesces to <=1 lightweight transform per frame, 0 full syncs during drag, 1 Undo step and settled panels stay quiet',
    (tester) async {
      // Populate ~200 clips so settledState behavior is exercised on a heavy project.
      for (var i = 0; i < 199; i++) {
        project.addTextClip(content: 'Clip $i');
      }
      project.addTextClip(content: 'Hero');
      final initial = selectedClip().copyWith(
        transform: const ClipTransform(posX: 0.25, posY: -0.2),
      );
      project.updateClip(initial);

      var settledBuilds = 0;
      await pumpPreview(tester, onSettledBuild: () => settledBuilds++);
      final settledBeforeDrag = settledBuilds;

      final fullBefore = engine.fullSyncCalls;
      final fastBefore = engine.transformPreviewCalls;
      final syncCountBefore = project.debugEngineSyncCount;
      final fastCountBefore = project.debugEngineTransformPreviewCount;

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(AspectRatio).first),
        kind: PointerDeviceKind.mouse,
      );
      // 4 pointer moves per frame across 10 frames = 40 raw pointer events.
      const frames = 10;
      const movesPerFrame = 4;
      for (var f = 0; f < frames; f++) {
        for (var m = 0; m < movesPerFrame; m++) {
          await gesture.moveBy(const Offset(2.0, 1.5));
        }
        await tester.pump(const Duration(milliseconds: 16));
      }

      // During the drag: zero full JSON syncs, at most 1 fast transform per frame.
      expect(engine.fullSyncCalls - fullBefore, 0);
      expect(project.debugEngineSyncCount - syncCountBefore, 0);
      expect(engine.transformPreviewCalls - fastBefore, greaterThanOrEqualTo(1));
      expect(engine.transformPreviewCalls - fastBefore, lessThanOrEqualTo(frames));
      expect(
        project.debugEngineTransformPreviewCount - fastCountBefore,
        engine.transformPreviewCalls - fastBefore,
      );
      expect(engine.lastTransformClipId, initial.id);
      expect(settledBuilds, settledBeforeDrag,
          reason: 'Settled panels must not rebuild while dragging on preview');

      // Release performs a full sync and commits exactly one Undo step.
      await gesture.up();
      await tester.pump();
      expect(engine.fullSyncCalls - fullBefore, 1);
      expect(project.debugEngineSyncCount - syncCountBefore, 1);
      expect(settledBuilds, greaterThan(settledBeforeDrag));

      final movedX = selectedClip().transform.posX;
      final movedY = selectedClip().transform.posY;
      expect(movedX, isNot(closeTo(0.25, 1e-6)));
      expect(movedY, isNot(closeTo(-0.2, 1e-6)));

      // Single Undo returns straight to the pre-drag position.
      project.undo();
      expect(selectedClip().transform.posX, closeTo(0.25, 1e-9));
      expect(selectedClip().transform.posY, closeTo(-0.2, 1e-9));

      // Redo restores the dragged position.
      project.redo();
      expect(selectedClip().transform.posX, closeTo(movedX, 1e-9));
      expect(selectedClip().transform.posY, closeTo(movedY, 1e-9));
    },
  );

  testWidgets(
    'Esc cancels preview drag, restores clip and engine without creating Undo step',
    (tester) async {
      project.addTextClip(content: 'Title');
      final start = selectedClip().copyWith(
        transform: const ClipTransform(posX: 0.3, posY: 0.4),
      );
      project.updateClip(start);
      await pumpPreview(tester);

      final size = tester.getSize(find.byType(AspectRatio).first);
      final fullBefore = engine.fullSyncCalls;

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(AspectRatio).first),
        kind: PointerDeviceKind.mouse,
      );
      // Move into center snap so a snap guide is visible too.
      await gesture.moveBy(const Offset(10, 0));
      await gesture.moveBy(const Offset(-10, 0));
      await gesture.moveBy(Offset(-0.3 * size.width / 2 + 2, 0));
      await tester.pump();
      expect(selectedClip().transform.posX, 0.0);
      expect(find.byKey(const ValueKey('snap-guide-x')), findsOneWidget);
      expect(project.isPreviewDragActive, isTrue);

      // Press Escape mid-drag.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(project.isPreviewDragActive, isFalse);
      expect(find.byKey(const ValueKey('snap-guide-x')), findsNothing);
      expect(selectedClip().transform.posX, closeTo(0.3, 1e-9));
      expect(selectedClip().transform.posY, closeTo(0.4, 1e-9));
      expect(engine.fullSyncCalls - fullBefore, 1,
          reason: 'Cancel syncs engine back to original state');

      // Releasing mouse after Esc must not commit anything.
      await gesture.moveBy(const Offset(30, 30));
      await gesture.up();
      await tester.pump();
      expect(selectedClip().transform.posX, closeTo(0.3, 1e-9));
      expect(selectedClip().transform.posY, closeTo(0.4, 1e-9));

      // Undo should undo the earlier updateClip (to 0,0), proving the cancelled
      // drag added zero Undo entries.
      project.undo();
      expect(selectedClip().transform.posX, closeTo(0.0, 1e-9));
      expect(selectedClip().transform.posY, closeTo(0.0, 1e-9));
    },
  );

  testWidgets('video clip preview drag also uses lightweight transform path',
      (tester) async {
    const asset = MediaAsset(
      id: 'vid_asset',
      name: 'sample.mp4',
      filePath: 'C:/nonexistent/sample.mp4',
      type: MediaAssetType.video,
      durationUs: 2000000,
      width: 1920,
      height: 1080,
    );
    project.addAssetToTimeline(asset, startUs: 0);
    final videoClip = selectedClip();
    expect(videoClip.kind, ClipKind.video);
    await pumpPreview(tester);

    final fullBefore = engine.fullSyncCalls;
    final fastBefore = engine.transformPreviewCalls;

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(AspectRatio).first),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(18, -12));
    await gesture.moveBy(const Offset(12, -8));
    await tester.pump(const Duration(milliseconds: 16));

    expect(engine.fullSyncCalls - fullBefore, 0);
    expect(engine.transformPreviewCalls - fastBefore, 1);
    expect(engine.lastTransformClipId, videoClip.id);

    await gesture.up();
    await tester.pump();
    expect(engine.fullSyncCalls - fullBefore, 1);
  });
}
