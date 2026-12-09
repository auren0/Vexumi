import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/timeline/timeline_auto_scroll.dart';
import 'package:vexumi/ui/widgets/timeline/timeline_panel.dart';

class _NoopRepo extends ProjectRepository {
  _NoopRepo(super.cache);

  @override
  Future<void> markSessionActive() async {}

  @override
  Future<void> clearSessionActive() async {}

  @override
  Future<VideoProject?> checkCrashRecovery() async => null;

  @override
  Future<void> writeAutosave(VideoProject project) async {}

  @override
  Future<List<MediaAsset>> verifyMissingAssets(List<MediaAsset> assets) async =>
      assets;
}

void main() {
  group('Timeline auto-scroll math', () {
    test('velocity is zero in center and ramps smoothly toward/past edges', () {
      const vw = 800.0;
      expect(
        computePlayheadEdgeScrollVelocityPxPerSec(
          viewportLocalX: 400.0,
          viewportWidth: vw,
        ),
        0.0,
      );

      // Approaching right edge (edgeZone = 64 -> threshold = 736)
      final vRightNear = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 752.0,
        viewportWidth: vw,
      );
      final vRightEdge = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 800.0,
        viewportWidth: vw,
      );
      final vRightPast = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 860.0,
        viewportWidth: vw,
      );
      final vRightFar = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 2000.0,
        viewportWidth: vw,
      );
      expect(vRightNear, greaterThan(0));
      expect(vRightEdge, greaterThan(vRightNear));
      expect(vRightPast, greaterThan(vRightEdge));
      expect(vRightFar, greaterThanOrEqualTo(vRightPast));
      expect(vRightFar, lessThanOrEqualTo(1600.0));

      // Approaching left edge (edgeZone = 64)
      final vLeftNear = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 48.0,
        viewportWidth: vw,
      );
      final vLeftEdge = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: 0.0,
        viewportWidth: vw,
      );
      final vLeftPast = computePlayheadEdgeScrollVelocityPxPerSec(
        viewportLocalX: -60.0,
        viewportWidth: vw,
      );
      expect(vLeftNear, lessThan(0));
      expect(vLeftEdge, lessThan(vLeftNear));
      expect(vLeftPast, lessThan(vLeftEdge));
      expect(vLeftNear, closeTo(-vRightNear, 0.001));
      expect(vLeftEdge, closeTo(-vRightEdge, 0.001));
    });

    test('scroll offset is strictly bounded to [0, maxScrollExtent]', () {
      final atRight = computeNextAutoScrollOffset(
        currentOffset: 990.0,
        maxScrollExtent: 1000.0,
        velocityPxPerSec: 1200.0,
        dtSec: 0.05,
      );
      expect(atRight, 1000.0);

      final atLeft = computeNextAutoScrollOffset(
        currentOffset: 10.0,
        maxScrollExtent: 1000.0,
        velocityPxPerSec: -1200.0,
        dtSec: 0.05,
      );
      expect(atLeft, 0.0);
    });

    test('computeScrubTargetUs respects zoom, RationalTime FPS, snapping & bounds',
        () {
      // Different zoom levels map pixel X to microseconds accurately
      final tLowZoom = computeScrubTargetUs(
        contentX: 300.0,
        zoomPxPerSec: 30.0, // 10s
        maxTimelineUs: 60000000,
        fps: FrameRate.fps30,
      );
      final tHighZoom = computeScrubTargetUs(
        contentX: 300.0,
        zoomPxPerSec: 300.0, // 1s
        maxTimelineUs: 60000000,
        fps: FrameRate.fps30,
      );
      expect(tLowZoom, 10000000);
      expect(tHighZoom, 1000000);

      // Clamped to project/timeline bounds (no infinite timeline scrub)
      expect(
        computeScrubTargetUs(
          contentX: 999999.0,
          zoomPxPerSec: 90.0,
          maxTimelineUs: 60000000,
          fps: FrameRate.fps30,
        ),
        60000000,
      );
      expect(
        computeScrubTargetUs(
          contentX: -500.0,
          zoomPxPerSec: 90.0,
          maxTimelineUs: 60000000,
          fps: FrameRate.fps30,
        ),
        0,
      );

      // Snapping to clip boundary when enabled and not auto-scrolling
      final snapped = computeScrubTargetUs(
        contentX: 182.0, // 2.022s at 90 px/s -> 2px from 2.0s clip edge
        zoomPxPerSec: 90.0,
        maxTimelineUs: 60000000,
        fps: FrameRate.fps30,
        snapEnabled: true,
        isAutoScrolling: false,
        clipBoundaryPointsUs: const [0, 2000000],
      );
      expect(snapped, 2000000);
    });

    test('playback follow uses predictable page turns without jitter', () {
      // Playhead comfortably inside visible viewport -> no scroll
      expect(
        computePlaybackFollowOffset(
          playheadX: 300.0,
          currentScrollOffset: 0.0,
          viewportWidth: 800.0,
          maxScrollExtent: 4000.0,
        ),
        isNull,
      );

      // Playhead crosses right trigger margin -> page turn scroll
      final pageTurn = computePlaybackFollowOffset(
        playheadX: 760.0,
        currentScrollOffset: 0.0,
        viewportWidth: 800.0,
        maxScrollExtent: 4000.0,
      );
      expect(pageTurn, isNotNull);
      expect(pageTurn!, closeTo(680.0, 1.0));

      // Playhead loops back before left edge -> scrolls back cleanly
      final loopBack = computePlaybackFollowOffset(
        playheadX: 10.0,
        currentScrollOffset: 680.0,
        viewportWidth: 800.0,
        maxScrollExtent: 4000.0,
      );
      expect(loopBack, 0.0);
    });
  });

  group('TimelinePanel playhead drag auto-scroll & playback follow widgets', () {
    Future<(Directory, SqliteCacheService, EngineController, ProviderContainer)>
        pumpTimeline(WidgetTester tester, {double zoomPxPerSec = 90.0}) async {
      tester.view.physicalSize = const Size(1200, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tmp = Directory.systemTemp.createTempSync('vexumi_autoscroll_ui_');
      final cache = SqliteCacheService();
      await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
      final engine = EngineController(
        initialWidth: 320,
        initialHeight: 180,
        cacheBudgetMb: 32,
      );

      addTearDown(() async {
        engine.dispose();
        cache.dispose();
        await tester.runAsync(() async {
          try {
            if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          } catch (_) {}
        });
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sqliteCacheProvider.overrideWithValue(cache),
            projectRepositoryProvider.overrideWithValue(_NoopRepo(cache)),
            engineControllerProvider.overrideWithValue(engine),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 1200,
                height: 320,
                child: TimelinePanel(isCompact: false),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(TimelinePanel)),
      );
      container.read(playbackProvider.notifier).setZoom(zoomPxPerSec);
      await tester.pump();
      return (tmp, cache, engine, container);
    }

    ScrollController findHorizontalScroll(WidgetTester tester) {
      final scrollView = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView).first,
      );
      return scrollView.controller!;
    }

    testWidgets(
      'dragging playhead past right edge auto-scrolls right, continues while held, and stops immediately on release',
      (WidgetTester tester) async {
        final (_, _, _, container) =
            await pumpTimeline(tester, zoomPxPerSec: 120.0);
        final hScroll = findHorizontalScroll(tester);
        final playbackNotifier = container.read(playbackProvider.notifier);

        expect(hScroll.offset, 0.0);
        expect(hScroll.position.maxScrollExtent, greaterThan(500.0));

        final rulerFinder = find.byKey(const ValueKey('timeline_ruler'));
        final rulerRect = tester.getRect(rulerFinder);
        final startPos = Offset(rulerRect.left + 120, rulerRect.center.dy);
        // Drag past the right edge of the 1200px window
        final pastRightPos = Offset(1240.0, rulerRect.center.dy);

        final gesture = await tester.startGesture(startPos);
        await tester.pump();
        await gesture.moveTo(pastRightPos);
        await tester.pump();

        // Hold pointer past right edge without moving mouse -> must keep scrolling & moving playhead
        final offsetAfterMove = hScroll.offset;
        final playheadAfterMove = playbackNotifier.playheadUs.value;
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }

        final offsetWhileHeld = hScroll.offset;
        final playheadWhileHeld = playbackNotifier.playheadUs.value;
        expect(offsetWhileHeld, greaterThan(offsetAfterMove + 50.0));
        expect(playheadWhileHeld, greaterThan(playheadAfterMove));

        // Release mouse -> auto-scroll must stop IMMEDIATELY
        await gesture.up();
        await tester.pump();
        final offsetAtRelease = hScroll.offset;
        final playheadAtRelease = playbackNotifier.playheadUs.value;

        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(hScroll.offset, offsetAtRelease);
        expect(playbackNotifier.playheadUs.value, playheadAtRelease);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'dragging playhead to left edge auto-scrolls left and stops at 0 without infinite scrolling',
      (WidgetTester tester) async {
        final (_, _, _, container) =
            await pumpTimeline(tester, zoomPxPerSec: 180.0);
        final hScroll = findHorizontalScroll(tester);
        final playbackNotifier = container.read(playbackProvider.notifier);

        // Start scrolled partway into the timeline
        hScroll.jumpTo(400.0);
        await tester.pump();
        expect(hScroll.offset, 400.0);

        final rulerRect = tester.getRect(
          find.byKey(const ValueKey('timeline_ruler')),
        );
        // Header width is 172px, so visible lanes viewport starts at x=172
        final startPos = Offset(400.0, rulerRect.center.dy);
        final pastLeftPos = Offset(130.0, rulerRect.center.dy);

        final gesture = await tester.startGesture(startPos);
        await tester.pump();
        await gesture.moveTo(pastLeftPos);
        await tester.pump();

        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(hScroll.offset, lessThan(400.0));
        expect(hScroll.offset, greaterThanOrEqualTo(0.0));
        expect(playbackNotifier.playheadUs.value, greaterThanOrEqualTo(0));

        // Continue holding past left edge -> must clamp cleanly at 0.0
        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(hScroll.offset, 0.0);
        expect(playbackNotifier.playheadUs.value, 0);

        await gesture.up();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'dragging past right boundary clamps at maxScrollExtent with no infinite scrolling',
      (WidgetTester tester) async {
        await pumpTimeline(tester, zoomPxPerSec: 40.0);
        final hScroll = findHorizontalScroll(tester);
        final maxExt = hScroll.position.maxScrollExtent;
        expect(maxExt, greaterThan(0.0));

        hScroll.jumpTo((maxExt - 40.0).clamp(0.0, maxExt));
        await tester.pump();

        final rulerRect = tester.getRect(
          find.byKey(const ValueKey('timeline_ruler')),
        );
        final gesture =
            await tester.startGesture(Offset(500.0, rulerRect.center.dy));
        await tester.pump();
        await gesture.moveTo(Offset(1300.0, rulerRect.center.dy));
        await tester.pump();

        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(hScroll.offset, maxExt);
        expect(hScroll.position.maxScrollExtent, maxExt);

        await gesture.up();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'optional follow-playhead during playback follows only when enabled',
      (WidgetTester tester) async {
        final (_, _, _, container) =
            await pumpTimeline(tester, zoomPxPerSec: 120.0);
        final hScroll = findHorizontalScroll(tester);
        final playbackNotifier = container.read(playbackProvider.notifier);

        // Simulate active playback state
        playbackNotifier.play();
        await tester.pump();

        // Advance playhead past visible right edge (viewport ~1028px -> ~8.5s at 120px/s)
        playbackNotifier.playheadUs.value = 10000000; // 10s = 1200px
        await tester.pump();
        expect(hScroll.offset, greaterThan(0.0));

        // Disable followPlayhead -> further advances must NOT scroll
        container.read(settingsProvider.notifier).toggleFollowPlayhead();
        expect(container.read(settingsProvider).followPlayhead, false);
        await tester.pump();

        final offsetBefore = hScroll.offset;
        playbackNotifier.playheadUs.value = 30000000; // 30s = 3600px
        await tester.pump();
        expect(hScroll.offset, offsetBefore);

        playbackNotifier.pause();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
