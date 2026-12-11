// Stage 9.6.3 — graph editor UI: «Edit | Graphs» mode of the timeline panel,
// canvas geometry, selection, key/handle drags through the keyframe gesture
// API (one Undo step, Esc rollback, engine sync at most once per frame),
// toolbar/menu actions, auxiliary keys, RU/EN, 8 themes, narrow window, and
// a ~200-clip sync measurement.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/timeline/graph_editor_panel.dart';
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

const _pxPerSec = 200.0;

KeyframeTrack _track() => KeyframeTrack.normalized(keyframes: const [
      KeyframePoint(
        id: 'a',
        offsetUs: 0,
        value: 0.2,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: KeyframeTangent(0.4, 0.3),
        tangentMode: KeyframeTangentMode.aligned,
      ),
      KeyframePoint(
        id: 'b',
        offsetUs: 1000000,
        value: 0.8,
        interpolation: KeyframeInterpolation.easeInOut,
        inTangent: KeyframeTangent(0.3, 0.1),
      ),
      KeyframePoint(
        id: 'c',
        offsetUs: 2000000,
        value: -0.4,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: KeyframeTangent(0.6, -0.2),
      ),
      KeyframePoint(
        id: 'c_aux2500000',
        offsetUs: 2500000,
        value: 0.1,
        interpolation: KeyframeInterpolation.bezier,
        inTangent: KeyframeTangent(0.3, -0.1),
        outTangent: KeyframeTangent(0.3, 0.1),
        tangentMode: KeyframeTangentMode.aligned,
      ),
      KeyframePoint(id: 'd', offsetUs: 3000000, value: 0.5),
    ]);

TimelineClip _clip({String id = 'c1', int start = 0, KeyframeTrack? track}) =>
    TimelineClip(
      id: id,
      trackId: 'v1',
      kind: ClipKind.video,
      name: 'Clip $id',
      assetId: 'asset-1',
      timelineStartUs: start,
      durationUs: 4000000,
      sourceInUs: 0,
      maxSourceDurationUs: 20000000,
      transform: ClipTransform(posXTrack: track ?? _track()),
    );

class _Harness {
  _Harness(this.tester, this.container);
  final WidgetTester tester;
  final ProviderContainer container;

  ProjectNotifier get proj => container.read(projectProvider.notifier);
  TimelineClip get clip => container.read(projectProvider).project.clipById('c1')!;
  KeyframeTrack get posX => clip.transform.posXTrack;
  bool get canUndo => container.read(projectProvider).canUndo;

  GraphEditorPanelState get state =>
      tester.state<GraphEditorPanelState>(find.byType(GraphEditorPanel));

  Offset get canvasOrigin =>
      tester.getTopLeft(find.byKey(const ValueKey('graph_canvas')));

  /// Global position of key [id] on the canvas.
  Offset keyPos(String id) => canvasOrigin +
      state.layout!.keys.firstWhere((k) => k.key.id == id).position;

  Offset handlePos(String id, {required bool out}) {
    final k = state.layout!.keys.firstWhere((k) => k.key.id == id);
    return canvasOrigin + (out ? k.outHandle! : k.inHandle!);
  }

  String get status => tester
      .widget<Text>(find.byKey(const ValueKey('graph_status')))
      .data!;

  Future<void> openGraphs() async {
    await tester.tap(find.byKey(const ValueKey('timeline_mode_graph')));
    await tester.pump();
    await tester.pump();
  }
}

Future<_Harness> _pump(
  WidgetTester tester, {
  bool ru = false,
  AppThemeMode theme = AppThemeMode.dark,
  Size size = const Size(1400, 520),
  bool compact = false,
  List<TimelineClip>? clips,
  bool openGraphs = true,
  (SqliteCacheService, EngineController)? services,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  final (cache, engine) = services ?? await _services(tester);

  await tester.pumpWidget(ProviderScope(
    key: UniqueKey(),
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(_NoopRepo(cache)),
      engineControllerProvider.overrideWithValue(engine),
    ],
    child: MaterialApp(
      theme: buildVexumiTheme(themeMode: theme),
      home: Scaffold(
        body: SizedBox(
          width: size.width,
          height: size.height,
          child: TimelinePanel(isCompact: compact),
        ),
      ),
    ),
  ));
  await tester.pump();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(TimelinePanel)));
  container.read(settingsProvider.notifier)
    ..setLanguage(ru ? AppLanguage.ru : AppLanguage.en)
    ..setAutosaveEnabled(false);
  final proj = container.read(projectProvider.notifier);
  for (final c in clips ?? [_clip()]) {
    proj.applyEditorCommand(AddClipCommand(c));
  }
  container.read(playbackProvider.notifier)
    ..setZoom(_pxPerSec)
    ..selectClip('c1');
  await tester.pump();
  final h = _Harness(tester, container);
  if (openGraphs) await h.openGraphs();
  return h;
}

Future<(SqliteCacheService, EngineController)> _services(
    WidgetTester tester) async {
  final tmp = Directory.systemTemp.createTempSync('vexumi_s963_');
  final cache = SqliteCacheService();
  await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
  final engine =
      EngineController(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);
  addTearDown(() async {
    engine.dispose();
    cache.dispose();
    await tester.runAsync(() async {
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    });
  });
  return (cache, engine);
}

Future<TestGesture> _mouseDown(WidgetTester tester, Offset at) =>
    tester.startGesture(at,
        kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);

void main() {
  group('Stage 9.6.3 — mode switch and canvas', () {
    testWidgets('Edit | Graphs switch replaces the lanes and back', (t) async {
      final h = await _pump(t, openGraphs: false);
      expect(find.byType(GraphEditorPanel), findsNothing);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Graphs'), findsOneWidget);
      await h.openGraphs();
      expect(find.byType(GraphEditorPanel), findsOneWidget);
      expect(h.state.parameter, TransformParam.posX);
      for (final p in kGraphParams) {
        expect(find.byKey(ValueKey('graph_param_${p.name}')), findsOneWidget);
      }
      await t.tap(find.byKey(const ValueKey('timeline_mode_edit')));
      await t.pump();
      expect(find.byType(GraphEditorPanel), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('horizontal scroll position carries over between modes',
        (t) async {
      final h = await _pump(t, openGraphs: false);
      ScrollController lanes() =>
          t.widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first)
              .controller!;
      lanes().jumpTo(300);
      await t.pump();
      await h.openGraphs();
      final graph = t
          .widget<SingleChildScrollView>(
              find.byKey(const ValueKey('graph_hscroll')))
          .controller!;
      expect(graph.offset, 300);
      expect(h.state.layout!.geometry.scrollX, 300);
      graph.jumpTo(420);
      await t.pump();
      expect(h.state.layout!.keys.first.position.dx, closeTo(-420, 1e-9));
      await t.tap(find.byKey(const ValueKey('timeline_mode_edit')));
      await t.pump();
      await t.pump();
      expect(lanes().offset, 420);
      expect(t.takeException(), isNull);
    });

    testWidgets('empty state without a selected clip (RU)', (t) async {
      final h = await _pump(t, ru: true);
      h.container.read(playbackProvider.notifier).selectClip(null);
      await t.pump();
      expect(find.byKey(const ValueKey('graph_empty_state')), findsOneWidget);
      expect(find.textContaining('Выберите клип'), findsOneWidget);
      expect(find.text('Графики'), findsOneWidget);
    });

    testWidgets('keys sit on the shared time scale; aux keys are marked',
        (t) async {
      final h = await _pump(t);
      final layout = h.state.layout!;
      final g = layout.geometry;
      expect(g.pxPerSec, _pxPerSec);
      expect(layout.keys.map((k) => k.key.id),
          ['a', 'b', 'c', 'c_aux2500000', 'd']);
      for (final k in layout.keys) {
        expect(k.position.dx, closeTo(k.key.offsetUs / 1e6 * _pxPerSec, 1e-9));
        expect(g.valueOfY(k.position.dy), closeTo(k.key.value, 1e-9));
        expect(k.isAuxiliary, k.key.id == 'c_aux2500000');
      }
      expect(find.byKey(const ValueKey('graph_aux_legend')), findsOneWidget);
      expect(find.text('auxiliary'), findsOneWidget);

      // Hovering the auxiliary key explains it in the status line.
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: h.canvasOrigin + const Offset(5, 200));
      await mouse.moveTo(h.keyPos('c_aux2500000'));
      await t.pump();
      expect(h.status, contains('Auxiliary key'));
      expect(h.status, contains('key 4 of 5'));
      await mouse.removePointer();
    });

    testWidgets('click, Shift+click and box select; ruler click scrubs',
        (t) async {
      final h = await _pump(t);
      await t.tapAt(h.keyPos('b'));
      await t.pump();
      expect(h.state.selectedKeyIds, {'b'});
      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.tapAt(h.keyPos('d'));
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.pump();
      expect(h.state.selectedKeyIds, {'b', 'd'});
      // Handles appear only for bezier sides of selected keys: a→b is
      // bezier (in handle of b), b→c is ease_in_out (no out handle).
      final b = h.state.layout!.keys.firstWhere((k) => k.key.id == 'b');
      expect(b.inHandle, isNotNull);
      expect(b.outHandle, isNull);
      // Box over c and the aux key replaces the selection.
      final o = h.canvasOrigin;
      final g = await _mouseDown(
          t, Offset(h.keyPos('c').dx - 10, o.dy + 40));
      await g.moveTo(Offset(h.keyPos('c_aux2500000').dx + 10, o.dy + 380));
      await t.pump();
      await g.up();
      await t.pump();
      expect(h.state.selectedKeyIds, {'c', 'c_aux2500000'});
      // Ruler click moves the playhead (frame snapped).
      await t.tapAt(h.canvasOrigin + const Offset(300, 10));
      await t.pump();
      final playhead =
          h.container.read(playbackProvider.notifier).playheadUs.value;
      expect(playhead, closeTo(1500000, 40000));
    });
  });

  group('Stage 9.6.3 — gestures and Undo', () {
    testWidgets(
        'dragging a key = one Undo step; engine sync at most once per frame',
        (t) async {
      final h = await _pump(t);
      final before = h.posX;
      await t.tapAt(h.keyPos('b'));
      await t.pump();
      final start = h.keyPos('b');
      final syncs0 = h.proj.debugEngineSyncCount;
      final g = await _mouseDown(t, start);
      await t.pump();
      // 30 moves inside one frame: no sync yet (it waits for the frame).
      for (var i = 1; i <= 30; i++) {
        await g.moveTo(start + Offset(i * 2.0, -i * 1.0));
      }
      expect(h.proj.debugEngineSyncCount - syncs0, 0);
      await t.pump();
      expect(h.proj.debugEngineSyncCount - syncs0, 1);
      // 10 more frames with 4 moves each: one sync per frame.
      for (var f = 0; f < 10; f++) {
        for (var i = 0; i < 4; i++) {
          await g.moveBy(const Offset(1, 0));
        }
        await t.pump();
      }
      expect(h.proj.debugEngineSyncCount - syncs0, 11);
      await g.up();
      await t.pump();
      expect(h.proj.debugEngineSyncCount - syncs0, 12, reason: 'commit sync');
      final moved = h.posX.keyframes.firstWhere((k) => k.id == 'b');
      // +100 px at 200 px/s = +0.5 s, snapped to the frame grid.
      final fps = h.container.read(projectProvider).project.fps;
      expect(moved.offsetUs, fps.snapToFrameUs(1000000 + 500000));
      expect(moved.value, greaterThan(0.8));
      expect(h.canUndo, isTrue);
      h.proj.undo();
      await t.pump();
      expect(h.posX, before, reason: 'one Undo step reverts the whole drag');
      h.proj.redo();
      await t.pump();
      expect(h.posX.keyframes.firstWhere((k) => k.id == 'b').offsetUs,
          moved.offsetUs);
    });

    testWidgets('Esc during a drag rolls back without a history entry',
        (t) async {
      final h = await _pump(t);
      final before = h.posX;
      await t.tapAt(h.keyPos('c'));
      await t.pump();
      final g = await _mouseDown(t, h.keyPos('c'));
      await t.pump();
      await g.moveBy(const Offset(40, 30));
      await t.pump();
      expect(h.posX, isNot(before));
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(h.posX, before);
      await g.moveBy(const Offset(40, 30)); // ignored after Esc
      await g.up();
      await t.pump();
      expect(h.posX, before);
      h.proj.undo(); // reverts AddClip, not a phantom drag
      await t.pump();
      expect(h.container.read(projectProvider).project.clipById('c1'), isNull);
    });

    testWidgets('dragging a bezier handle edits it as one Undo step',
        (t) async {
      final h = await _pump(t);
      final before = h.posX;
      await t.tapAt(h.keyPos('a'));
      await t.pump();
      final hp = h.handlePos('a', out: true);
      final g = await _mouseDown(t, hp);
      await t.pump();
      await g.moveBy(const Offset(20, -30));
      await t.pump();
      await g.moveBy(const Offset(10, -10));
      await g.up();
      await t.pump();
      final a = h.posX.keyframes.first;
      expect(a.outTangent!.x, greaterThan(0.4));
      expect(a.outTangent!.y, greaterThan(0.3));
      h.proj.undo();
      await t.pump();
      expect(h.posX, before);
    });

    testWidgets('toolbar: interpolation, tangent mode, delete; Del key',
        (t) async {
      final h = await _pump(t);
      final before = h.posX;
      await t.tapAt(h.keyPos('b'));
      await t.pump();
      await t.tap(find.byKey(const ValueKey('graph_interp_bezier')));
      await t.pump();
      final b = h.posX.keyframes.firstWhere((k) => k.id == 'b');
      expect(b.interpolation, KeyframeInterpolation.bezier);
      for (var us = 1000000; us <= 2000000; us += 10000) {
        expect(h.posX.evaluateAt(us, fallbackValue: 0),
            closeTo(before.evaluateAt(us, fallbackValue: 0), 1e-12),
            reason: 'preset → Bezier must not move the curve');
      }
      await t.tap(find.byKey(const ValueKey('graph_mode_auto')));
      await t.pump();
      expect(h.posX.keyframes.firstWhere((k) => k.id == 'b').tangentMode,
          KeyframeTangentMode.auto);
      h.proj.undo();
      h.proj.undo();
      await t.pump();
      expect(h.posX, before);

      // Two keys deleted with Del = one Undo step.
      await t.tapAt(h.keyPos('b'));
      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.tapAt(h.keyPos('d'));
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.delete);
      await t.pump();
      expect(h.posX.keyframes.map((k) => k.id), ['a', 'c', 'c_aux2500000']);
      expect(h.container.read(projectProvider).project.clipById('c1'),
          isNotNull, reason: 'Del deletes keys, not the clip');
      h.proj.undo();
      await t.pump();
      expect(h.posX, before);
    });

    testWidgets('double-click adds a key on the curve; context menu (RU)',
        (t) async {
      final h = await _pump(t, ru: true);
      final before = h.posX;
      // Inside bezier segment a→b at 0.4 s.
      final at = h.canvasOrigin + Offset(0.4 * _pxPerSec, 300);
      await t.tapAt(at);
      await t.tapAt(at);
      await t.pump();
      expect(h.posX.keyframes.length, before.keyframes.length + 1);
      for (var us = 0; us <= 1000000; us += 5000) {
        expect(h.posX.evaluateAt(us, fallbackValue: 0),
            closeTo(before.evaluateAt(us, fallbackValue: 0), 1e-9));
      }
      expect(h.state.selectedKeyIds.length, 1);
      h.proj.undo();
      await t.pump();
      expect(h.posX, before);

      await t.tapAt(h.keyPos('d'), buttons: kSecondaryMouseButton);
      await t.pumpAndSettle();
      expect(find.text('Интерполяция: Удержание'), findsOneWidget);
      expect(find.text('Касательные: Авто'), findsOneWidget);
      await t.tap(find.text('Интерполяция: Удержание'));
      await t.pumpAndSettle();
      expect(h.posX.keyframes.last.interpolation, KeyframeInterpolation.hold);
    });

    testWidgets('locked track: drags and actions are refused', (t) async {
      final h = await _pump(t, ru: true);
      h.proj.toggleTrackLock('v1');
      await t.pump();
      final before = h.posX;
      await t.tapAt(h.keyPos('b'));
      await t.pump();
      final g = await _mouseDown(t, h.keyPos('b'));
      await t.pump();
      await g.moveBy(const Offset(30, 30));
      await g.up();
      await t.pump();
      expect(h.posX, same(before));
      expect(h.status, contains('заблокирована'));
      expect(
          t.widget<IconButton>(find.byKey(const ValueKey('graph_delete_keys')))
              .onPressed,
          isNull);
    });
  });

  group('Stage 9.6.3 — RU/EN, 8 themes, narrow window', () {
    testWidgets('every theme × language × width renders without errors',
        (t) async {
      final services = await _services(t);
      for (final theme in AppThemeMode.values) {
        for (final ru in [false, true]) {
          for (final narrow in [false, true]) {
            final h = await _pump(t,
                services: services,
                ru: ru,
                theme: theme,
                compact: narrow,
                size: narrow ? const Size(640, 360) : const Size(1400, 520));
            await t.tapAt(h.keyPos('c'));
            await t.pump();
            expect(t.takeException(), isNull,
                reason: '$theme ru=$ru narrow=$narrow');
            expect(find.text(ru ? 'Позиция X' : 'Position X'), findsWidgets);
            if (!narrow) {
              expect(find.text(ru ? 'Безье' : 'Bezier'), findsOneWidget);
              expect(find.text(ru ? 'вспомогательный' : 'auxiliary'),
                  findsOneWidget);
            }
            await t.pumpWidget(const SizedBox());
          }
        }
      }
    });
  });

  group('Stage 9.6.3 — performance on ~200 clips', () {
    testWidgets('drag on a 200-clip project: syncs ≤ frames + 1 (measured)',
        (t) async {
      final clips = [
        _clip(),
        for (var i = 1; i < 200; i++)
          _clip(id: 'x$i', start: 4000000 + i * 1000000),
      ];
      final h = await _pump(t, clips: clips);
      expect(h.container.read(projectProvider).project.clips.length, 200);

      // Cost of one full engine sync (serialization of 200 clips + FFI).
      final sw = Stopwatch()..start();
      const syncRuns = 30;
      for (var i = 0; i < syncRuns; i++) {
        h.proj.previewClipTransient(h.clip.copyWith(
            transform: h.clip.transform.withBaseValue(TransformParam.posY, i / 100)));
      }
      final syncMs = sw.elapsedMicroseconds / 1000 / syncRuns;

      await t.tapAt(h.keyPos('b'));
      await t.pump();
      final syncs0 = h.proj.debugEngineSyncCount;
      final g = await _mouseDown(t, h.keyPos('b'));
      await t.pump();
      const frames = 30;
      const movesPerFrame = 4;
      final moveSw = Stopwatch();
      for (var f = 0; f < frames; f++) {
        moveSw.start();
        for (var i = 0; i < movesPerFrame; i++) {
          await g.moveBy(const Offset(1, -0.5));
        }
        moveSw.stop();
        await t.pump();
      }
      await g.up();
      await t.pump();
      final syncs = h.proj.debugEngineSyncCount - syncs0;
      final moveMs = moveSw.elapsedMicroseconds / 1000 / (frames * movesPerFrame);
      // ignore: avoid_print
      print('GRAPH_PERF clips=200 frames=$frames moves=${frames * movesPerFrame} '
          'syncs=$syncs fullSyncMs=${syncMs.toStringAsFixed(2)} '
          'moveHandlerMs=${moveMs.toStringAsFixed(3)}');
      expect(syncs, lessThanOrEqualTo(frames + 1));
      expect(syncs, greaterThanOrEqualTo(frames));
      h.proj.undo();
      await t.pump();
      expect(h.posX, _track());
    });
  });
}
