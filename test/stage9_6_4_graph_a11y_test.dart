// Stage 9.6.4 — graph editor accessibility: a Semantics node per key and per
// handle with labels and actions, full keyboard control, the key table, live
// region announcements, RU/EN and contrast in the 8 themes.
//
// MSAA on a real Windows window is NOT covered here (stage 9.6.5).
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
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

const _ids = ['a', 'b', 'c', 'c_aux2500000', 'd'];

class _Harness {
  _Harness(this.tester, this.container, this.leaked);
  final WidgetTester tester;
  final ProviderContainer container;

  /// Keys that bubbled past the timeline panel (the app would act on them).
  final List<LogicalKeyboardKey> leaked;

  ProjectNotifier get proj => container.read(projectProvider.notifier);
  TimelineClip? get clipOrNull =>
      container.read(projectProvider).project.clipById('c1');
  TimelineClip get clip => clipOrNull!;
  KeyframeTrack get posX => clip.transform.posXTrack;
  KeyframePoint key(String id) =>
      posX.keyframes.firstWhere((k) => k.id == id);
  bool get canUndo => container.read(projectProvider).canUndo;

  GraphEditorPanelState get state =>
      tester.state<GraphEditorPanelState>(find.byType(GraphEditorPanel));

  String get said => state.announcement;

  Future<void> press(LogicalKeyboardKey key,
      {bool ctrl = false, bool shift = false, bool alt = false}) async {
    final mods = [
      if (ctrl) LogicalKeyboardKey.controlLeft,
      if (shift) LogicalKeyboardKey.shiftLeft,
      if (alt) LogicalKeyboardKey.altLeft,
    ];
    for (final m in mods) {
      await tester.sendKeyDownEvent(m);
    }
    await tester.sendKeyEvent(key);
    for (final m in mods.reversed) {
      await tester.sendKeyUpEvent(m);
    }
    await tester.pump();
  }

  /// Presses Tab until the focused widget matches.
  Future<void> tabTo(bool Function(BuildContext context) match) async {
    for (var i = 0; i < 200; i++) {
      await press(LogicalKeyboardKey.tab);
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx != null && match(ctx)) return;
    }
    fail('Tab never reached the control');
  }

  /// Enter on the button keyed [key], reached with Tab only.
  Future<void> activate(String key) async {
    await tabTo((c) =>
        c.findAncestorWidgetOfExactType<InkWell>()?.key == ValueKey(key));
    await press(LogicalKeyboardKey.enter);
    await tester.pump();
  }

  Future<void> tabToCanvas() => tabTo(
      (_) => FocusManager.instance.primaryFocus?.debugLabel ==
          'GraphEditorCanvas');

  /// Switches to graphs and focuses the canvas without the mouse.
  Future<void> openByKeyboard() async {
    await activate('timeline_mode_graph');
    await tester.pump();
    await tabToCanvas();
  }

  Future<void> openGraphs() async {
    await tester.tap(find.byKey(const ValueKey('timeline_mode_graph')));
    await tester.pump();
    await tester.pump();
  }

  SemanticsNode node(String key) =>
      tester.getSemantics(find.byKey(ValueKey(key)));
  SemanticsData data(String key) => node(key).getSemanticsData();

  Future<void> act(String key, SemanticsAction action) async {
    final n = node(key);
    n.owner!.performAction(n.id, action);
    await tester.pump();
  }

  Future<void> custom(String key, String label) async {
    final n = node(key);
    n.owner!.performAction(n.id, SemanticsAction.customAction,
        CustomSemanticsAction.getIdentifier(
            CustomSemanticsAction(label: label)));
    await tester.pump();
    await tester.pump();
  }

  List<String> customLabels(String key) => [
        for (final id in data(key).customSemanticsActionIds ?? const <int>[])
          CustomSemanticsAction.getAction(id)!.label!,
      ];

  Future<void> selectAll() async {
    for (final id in _ids) {
      state.selectKey(id, extend: true);
    }
    await tester.pump();
  }

  Future<void> type(String key, String text) async {
    await tester.enterText(find.byKey(ValueKey(key)), text);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump();
  }

  String field(String key) => tester
      .widget<TextField>(find.byKey(ValueKey(key)))
      .controller!
      .text;
}

Future<_Harness> _pump(
  WidgetTester tester, {
  bool ru = false,
  AppThemeMode theme = AppThemeMode.dark,
  Size size = const Size(1400, 520),
  bool compact = false,
  KeyframeTrack? track,
  bool openGraphs = true,
  (SqliteCacheService, EngineController)? services,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  final (cache, engine) = services ?? await _services(tester);
  final leaked = <LogicalKeyboardKey>[];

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
        // Stands for the editor workspace with its global shortcuts.
        body: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, e) {
            if (e is KeyDownEvent) leaked.add(e.logicalKey);
            return KeyEventResult.ignored;
          },
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: TimelinePanel(isCompact: compact),
          ),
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
  container.read(projectProvider.notifier).applyEditorCommand(AddClipCommand(
        TimelineClip(
          id: 'c1',
          trackId: 'v1',
          kind: ClipKind.video,
          name: 'Clip c1',
          assetId: 'asset-1',
          timelineStartUs: 0,
          durationUs: 4000000,
          sourceInUs: 0,
          maxSourceDurationUs: 20000000,
          transform: ClipTransform(posXTrack: track ?? _track()),
        ),
      ));
  container.read(playbackProvider.notifier)
    ..setZoom(200)
    ..selectClip('c1');
  await tester.pump();
  final h = _Harness(tester, container, leaked);
  if (openGraphs) await h.openGraphs();
  return h;
}

Future<(SqliteCacheService, EngineController)> _services(
    WidgetTester tester) async {
  final tmp = Directory.systemTemp.createTempSync('vexumi_s964_');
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

const _frame = 33333;

void main() {
  group('Stage 9.6.4 — Semantics tree', () {
    testWidgets('every key is its own node with label, value and actions (EN)',
        (t) async {
      final h = await _pump(t);
      for (var i = 0; i < _ids.length; i++) {
        final d = h.data('graph_sem_key_${_ids[i]}');
        expect(d.label, startsWith('Position X, key ${i + 1} of 5'));
        expect(d.hasAction(SemanticsAction.tap), isTrue);
        expect(d.hasAction(SemanticsAction.increase), isTrue);
        expect(d.hasAction(SemanticsAction.decrease), isTrue);
      }
      expect({for (final id in _ids) h.node('graph_sem_key_$id').id},
          hasLength(5));
      final a = h.data('graph_sem_key_a');
      expect(a.value, '0.00 s; 0.200; Bezier, Aligned');
      expect(a.increasedValue, '0.00 s; 0.210; Bezier, Aligned');
      expect(a.decreasedValue, '0.00 s; 0.190; Bezier, Aligned');
      expect(h.data('graph_sem_key_c_aux2500000').label,
          'Position X, key 4 of 5, auxiliary');
      expect(
          h.customLabels('graph_sem_key_a'),
          unorderedEquals([
            'Edit…',
            'Delete keyframe',
            'Interpolation type…',
            'Move one frame earlier',
            'Move one frame later',
          ]));
      final canvas = h.data('graph_canvas_semantics');
      expect(canvas.label, 'Curve graph: Position X, keyframes: 5');
      expect(canvas.hint, contains('Alt+Left'));
    });

    testWidgets('each drawn handle is a node with its own actions', (t) async {
      final h = await _pump(t);
      expect(find.byKey(const ValueKey('graph_sem_out_a')), findsNothing);
      await h.selectAll();
      const handles = ['out_a', 'in_b', 'out_c', 'in_c_aux2500000',
          'out_c_aux2500000', 'in_d'];
      for (final name in handles) {
        final d = h.data('graph_sem_$name');
        expect(d.label, contains('handle'), reason: name);
        expect(d.value, contains('% of segment'), reason: name);
        expect(d.hasAction(SemanticsAction.increase), isTrue, reason: name);
        expect(h.customLabels('graph_sem_$name'),
            containsAll(['Lengthen handle', 'Shorten handle', 'Edit…']));
      }
      expect(h.data('graph_sem_out_a').label,
          'Position X, key 1 of 5, out handle');
      expect(h.data('graph_sem_out_a').value,
          'length 40 % of segment; value 0.500');
      expect(h.data('graph_sem_out_a').increasedValue,
          'length 40 % of segment; value 0.510');
      expect({for (final n in handles) h.node('graph_sem_$n').id},
          hasLength(6));
    });

    testWidgets('RU labels and values', (t) async {
      final h = await _pump(t, ru: true);
      final a = h.data('graph_sem_key_a');
      expect(a.label, 'Позиция X, ключ 1 из 5');
      expect(a.value, '0,00 с; 0,200; Безье, Выровненные');
      expect(h.customLabels('graph_sem_key_a'), contains('Удалить ключ'));
      h.state.selectKey('a');
      await t.pump();
      expect(h.data('graph_sem_out_a').label,
          'Позиция X, ключ 1 из 5, исходящая ручка');
      expect(h.data('graph_canvas_semantics').label,
          'График кривой: Позиция X, ключей: 5');
    });

    testWidgets('node actions edit through Undo steps', (t) async {
      final h = await _pump(t);
      await h.act('graph_sem_key_b', SemanticsAction.tap);
      expect(h.state.selectedKeyIds, {'b'});
      await h.act('graph_sem_key_b', SemanticsAction.increase);
      expect(h.key('b').value, closeTo(0.81, 1e-9));
      expect(h.said, startsWith('Changed. Position X, key 2 of 5'));
      h.proj.undo();
      await t.pump();
      expect(h.key('b').value, closeTo(0.8, 1e-9));
      await h.act('graph_sem_key_b', SemanticsAction.decrease);
      expect(h.key('b').value, closeTo(0.79, 1e-9));

      await h.custom('graph_sem_key_b', 'Move one frame later');
      expect(h.key('b').offsetUs, closeTo(1000000 + _frame, 2));
      await h.custom('graph_sem_key_b', 'Move one frame earlier');
      expect(h.key('b').offsetUs, closeTo(1000000, 2));

      h.state.selectKey('a');
      await t.pump();
      await h.act('graph_sem_out_a', SemanticsAction.increase);
      expect(h.key('a').outTangent!.y, closeTo(0.31, 1e-9));
      await h.custom('graph_sem_out_a', 'Lengthen handle');
      expect(h.key('a').outTangent!.x, closeTo(0.45, 1e-9));

      await h.custom('graph_sem_key_d', 'Delete keyframe');
      expect(h.posX.keyframes, hasLength(4));
      expect(h.said, 'Keyframes deleted: 1');

      await h.custom('graph_sem_key_b', 'Edit…');
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('keys scrolled out of view stay in the tree', (t) async {
      final h = await _pump(t);
      t
          .widget<SingleChildScrollView>(
              find.byKey(const ValueKey('graph_hscroll')))
          .controller!
          .jumpTo(500);
      await t.pump();
      expect(h.state.layout!.keys.first.position.dx, lessThan(0));
      for (final id in _ids) {
        expect(h.data('graph_sem_key_$id').label, isNotEmpty);
      }
    });

    testWidgets('locked track: nodes stay, editing actions are gone',
        (t) async {
      final h = await _pump(t);
      h.proj.toggleTrackLock('v1');
      await t.pump();
      h.state.selectKey('a');
      await t.pump();
      for (final key in ['graph_sem_key_a', 'graph_sem_out_a']) {
        final d = h.data(key);
        expect(d.hasAction(SemanticsAction.increase), isFalse);
        expect(d.customSemanticsActionIds ?? const [], isEmpty);
        expect(d.value, isNotEmpty);
      }
    });
  });

  group('Stage 9.6.4 — keyboard', () {
    testWidgets('select, move and change value with the keyboard only',
        (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();

      await h.press(LogicalKeyboardKey.arrowRight);
      expect(h.state.activeKeyId, 'a');
      expect(h.said,
          'Position X, key 1 of 5: 0.00 s; 0.200; Bezier, Aligned');
      await h.press(LogicalKeyboardKey.arrowRight);
      expect(h.state.selectedKeyIds, {'b'});
      await h.press(LogicalKeyboardKey.arrowRight, shift: true);
      expect(h.state.selectedKeyIds, {'b', 'c'});
      await h.press(LogicalKeyboardKey.arrowLeft, shift: true);
      expect(h.state.selectedKeyIds, {'b'});
      await h.press(LogicalKeyboardKey.end);
      expect(h.state.activeKeyId, 'd');
      await h.press(LogicalKeyboardKey.home);
      expect(h.state.activeKeyId, 'a');
      await h.press(LogicalKeyboardKey.arrowRight);

      await h.press(LogicalKeyboardKey.arrowRight, alt: true);
      expect(h.key('b').offsetUs, closeTo(1000000 + _frame, 2));
      await h.press(LogicalKeyboardKey.keyZ, ctrl: true);
      expect(h.key('b').offsetUs, 1000000);
      expect(h.said, startsWith('Undone'));
      await h.press(LogicalKeyboardKey.keyY, ctrl: true);
      expect(h.key('b').offsetUs, closeTo(1000000 + _frame, 2));
      expect(h.said, startsWith('Redone'));
      await h.press(LogicalKeyboardKey.keyY, ctrl: true);
      expect(h.said, 'Nothing to redo');
      await h.press(LogicalKeyboardKey.arrowLeft, alt: true, shift: true);
      expect(h.key('b').offsetUs, closeTo(1000000 - 9 * _frame, 20));

      await h.press(LogicalKeyboardKey.arrowUp);
      expect(h.key('b').value, closeTo(0.81, 1e-9));
      await h.press(LogicalKeyboardKey.arrowUp, shift: true);
      expect(h.key('b').value, closeTo(0.91, 1e-9));
      await h.press(LogicalKeyboardKey.arrowDown);
      expect(h.key('b').value, closeTo(0.90, 1e-9));
      h.proj.undo();
      await t.pump();
      expect(h.key('b').value, closeTo(0.91, 1e-9),
          reason: 'one press = one Undo step');

      // A held arrow keeps working and never moves the focus away.
      await t.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await t.sendKeyRepeatEvent(LogicalKeyboardKey.arrowUp);
      await t.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await t.pump();
      expect(h.key('b').value, closeTo(0.93, 1e-9));

      await h.press(LogicalKeyboardKey.home);
      await h.press(LogicalKeyboardKey.arrowLeft, alt: true);
      expect(h.key('a').offsetUs, 0);
      expect(h.said, startsWith('Unchanged'));
      h.proj.undo();
      await t.pump();
      expect(h.key('b').value, closeTo(0.92, 1e-9),
          reason: 'an edit at the limit leaves no empty Undo step');

      expect(h.leaked, isNot(contains(LogicalKeyboardKey.arrowUp)));
      expect(h.leaked, isNot(contains(LogicalKeyboardKey.arrowRight)));
    });

    testWidgets('interpolation, tangent mode, parameter and Escape',
        (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.arrowRight);

      await h.press(LogicalKeyboardKey.digit2);
      expect(h.key('b').interpolation, KeyframeInterpolation.linear);
      expect(h.said, contains('Linear'));
      await h.press(LogicalKeyboardKey.numpad1);
      expect(h.key('b').interpolation, KeyframeInterpolation.hold);
      await h.press(LogicalKeyboardKey.digit6);
      expect(h.key('b').interpolation, KeyframeInterpolation.bezier);
      await h.press(LogicalKeyboardKey.keyT);
      expect(h.key('b').tangentMode, KeyframeTangentMode.auto);
      await h.press(LogicalKeyboardKey.keyT);
      expect(h.key('b').tangentMode, KeyframeTangentMode.aligned);

      await h.press(LogicalKeyboardKey.pageDown);
      expect(h.state.parameter, TransformParam.posY);
      expect(h.said, 'Parameter: Position Y, keyframes: 0');
      await h.press(LogicalKeyboardKey.arrowUp);
      expect(h.said, startsWith('No keyframe selected'));
      await h.press(LogicalKeyboardKey.pageUp);
      expect(h.state.parameter, TransformParam.posX);

      await h.press(LogicalKeyboardKey.arrowRight);
      expect(h.state.selectedKeyIds, isNotEmpty);
      await h.press(LogicalKeyboardKey.escape);
      expect(h.state.selectedKeyIds, isEmpty);
    });

    testWidgets('handles', (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.keyH);
      expect(h.state.activeHandleOut, isTrue);
      expect(h.said, startsWith('Position X, key 1 of 5, out handle'));
      await h.press(LogicalKeyboardKey.arrowRight);
      expect(h.key('a').outTangent!.x, closeTo(0.41, 1e-9));
      await h.press(LogicalKeyboardKey.arrowLeft, shift: true);
      expect(h.key('a').outTangent!.x, closeTo(0.31, 1e-9));
      await h.press(LogicalKeyboardKey.arrowUp);
      expect(h.key('a').outTangent!.y, closeTo(0.31, 1e-9));
      expect(h.key('a').tangentMode, KeyframeTangentMode.aligned);
      await h.press(LogicalKeyboardKey.arrowDown, alt: true);
      expect(h.key('a').tangentMode, KeyframeTangentMode.free);
      h.proj.undo();
      await t.pump();
      expect(h.key('a').tangentMode, KeyframeTangentMode.aligned);

      await h.press(LogicalKeyboardKey.escape);
      expect(h.state.activeHandleOut, isNull);
      expect(h.state.selectedKeyIds, {'a'});

      // In handle: screen right shortens it.
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.keyH);
      expect(h.state.activeHandleOut, isFalse);
      await h.press(LogicalKeyboardKey.arrowRight);
      expect(h.key('b').inTangent!.x, closeTo(0.29, 1e-9));
      await h.press(LogicalKeyboardKey.keyH);
      expect(h.state.activeHandleOut, isNull);
    });

    testWidgets('handles of a key without bezier sides are announced',
        (t) async {
      final h = await _pump(t,
          openGraphs: false,
          track: KeyframeTrack.normalized(keyframes: const [
            KeyframePoint(id: 'a', offsetUs: 0, value: 0.1),
            KeyframePoint(id: 'b', offsetUs: 1000000, value: 0.4),
          ]));
      await h.openByKeyboard();
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.keyH);
      expect(h.state.activeHandleOut, isNull);
      expect(h.said, startsWith('This key has no handles'));
    });

    testWidgets('insert and delete; Delete never reaches the clip', (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();

      await h.press(LogicalKeyboardKey.delete);
      expect(h.said, startsWith('No keyframe selected'));
      expect(h.clipOrNull, isNotNull);

      h.container.read(playbackProvider.notifier).seekUs(500000);
      await t.pump();
      await h.press(LogicalKeyboardKey.insert);
      expect(h.posX.keyframes, hasLength(6));
      expect(h.key(h.state.activeKeyId!).offsetUs, closeTo(500000, _frame));
      expect(h.said, startsWith('Added. Position X, key 2 of 6'));
      await h.press(LogicalKeyboardKey.delete);
      expect(h.posX.keyframes, hasLength(5));
      expect(h.said, 'Keyframes deleted: 1');
      await h.press(LogicalKeyboardKey.keyK);
      expect(h.posX.keyframes, hasLength(6));
      await h.press(LogicalKeyboardKey.backspace);
      expect(h.posX.keyframes, hasLength(5));

      // Home works with nothing selected too.
      expect(h.state.selectedKeyIds, isEmpty);
      await h.press(LogicalKeyboardKey.home);
      expect(h.state.activeKeyId, 'a');
      await h.press(LogicalKeyboardKey.arrowRight); // b
      await h.press(LogicalKeyboardKey.insert, shift: true);
      expect(h.key(h.state.activeKeyId!).offsetUs, closeTo(1500000, _frame));
      expect(h.posX.keyframes, hasLength(6));
      expect(h.leaked, isNot(contains(LogicalKeyboardKey.delete)));
      expect(h.leaked, isNot(contains(LogicalKeyboardKey.backspace)));
    });

    testWidgets('Shift+F10 opens the key menu; F fits', (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.f10, shift: true);
      await t.pumpAndSettle();
      expect(find.text('Delete keyframes'), findsOneWidget);
      await h.press(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.text('Delete keyframes'), findsNothing);

      double span() =>
          h.state.layout!.geometry.vMax - h.state.layout!.geometry.vMin;
      final before = span();
      await h.press(LogicalKeyboardKey.equal);
      expect(span(), closeTo(before / 1.15, 1e-9));
      await h.press(LogicalKeyboardKey.minus);
      expect(span(), closeTo(before, 1e-9));
      await h.press(LogicalKeyboardKey.keyF);
      await h.press(LogicalKeyboardKey.keyA, ctrl: true);
      expect(h.state.selectedKeyIds, _ids.toSet());
      expect(h.said, '5 selected');
      expect(h.leaked, isNot(contains(LogicalKeyboardKey.keyA)));
      expect(t.takeException(), isNull);
    });

    testWidgets('shortcut help opens without a mouse', (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.activate('timeline_mode_graph');
      await h.tabTo((c) =>
          c.findAncestorWidgetOfExactType<IconButton>()?.key ==
          const ValueKey('graph_keyboard_help'));
      await h.press(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.textContaining('Alt+Left'), findsOneWidget);
      await h.press(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('Enter: numeric dialog, one Undo step, focus returns',
        (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.openByKeyboard();
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.arrowRight);
      await h.press(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(h.field('graph_edit_time'), '1.000');
      expect(h.field('graph_edit_value'), '0.800');

      await t.enterText(
          find.byKey(const ValueKey('graph_edit_value')), 'abc');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect(find.text('Enter a number'), findsOneWidget);
      expect(h.key('b').value, closeTo(0.8, 1e-9));

      await t.enterText(find.byKey(const ValueKey('graph_edit_time')), '1,2');
      await t.enterText(
          find.byKey(const ValueKey('graph_edit_value')), '0.55');
      await t.enterText(find.byKey(const ValueKey('graph_edit_in_x')), '50');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(h.key('b').offsetUs, closeTo(1200000, 2));
      expect(h.key('b').value, closeTo(0.55, 1e-9));
      expect(h.key('b').inTangent!.x, closeTo(0.5, 1e-9));
      expect(FocusManager.instance.primaryFocus?.debugLabel,
          'GraphEditorCanvas');
      h.proj.undo();
      await t.pump();
      expect(h.key('b').offsetUs, 1000000);
      expect(h.key('b').value, closeTo(0.8, 1e-9));
      expect(h.key('b').inTangent!.x, closeTo(0.3, 1e-9));

      await h.press(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      await h.press(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });
  });

  group('Stage 9.6.4 — key table', () {
    testWidgets('reached by keyboard; time and value edits with Undo/Redo',
        (t) async {
      final h = await _pump(t, openGraphs: false);
      await h.activate('timeline_mode_graph');
      await h.activate('graph_view_table');
      expect(h.state.tableMode, isTrue);
      for (final id in _ids) {
        expect(find.byKey(ValueKey('graph_row_$id')), findsOneWidget);
      }
      expect(h.field('graph_row_time_b'), '1.000');
      expect(h.field('graph_row_value_b'), '0.800');

      await h.type('graph_row_time_b', '1.2');
      expect(h.key('b').offsetUs, closeTo(1200000, 2));
      expect(h.field('graph_row_time_b'), '1.200');
      expect(h.state.selectedKeyIds, {'b'});
      await h.type('graph_row_value_b', '0,25');
      expect(h.key('b').value, closeTo(0.25, 1e-9));
      expect(h.said, startsWith('Changed. Position X, key 2 of 5'));

      h.proj.undo();
      await t.pump();
      expect(h.key('b').value, closeTo(0.8, 1e-9));
      expect(h.field('graph_row_value_b'), '0.800');
      h.proj.redo();
      await t.pump();
      expect(h.field('graph_row_value_b'), '0.250');

      await h.type('graph_row_value_b', 'oops');
      expect(h.said, 'Enter a number');
      expect(h.field('graph_row_value_b'), '0.250');
      expect(h.key('b').value, closeTo(0.25, 1e-9));
      expect(t.takeException(), isNull);
    });

    testWidgets('interpolation, tangent mode and row buttons', (t) async {
      final h = await _pump(t);
      await t.tap(find.byKey(const ValueKey('graph_view_table')));
      await t.pump();

      await t.tap(find.byKey(const ValueKey('graph_row_interp_b')));
      await t.pumpAndSettle();
      await t.tap(find.text('Linear').last);
      await t.pumpAndSettle();
      expect(h.key('b').interpolation, KeyframeInterpolation.linear);
      await t.tap(find.byKey(const ValueKey('graph_row_mode_b')));
      await t.pumpAndSettle();
      await t.tap(find.text('Free').last);
      await t.pumpAndSettle();
      expect(h.key('b').tangentMode, KeyframeTangentMode.free);
      h.proj.undo();
      await t.pump();
      expect(h.key('b').tangentMode, isNull);
      expect(h.key('b').interpolation, KeyframeInterpolation.linear);

      await t.tap(find.byKey(const ValueKey('graph_row_insert_b')));
      await t.pump();
      expect(h.posX.keyframes, hasLength(6));
      expect(h.key(h.state.activeKeyId!).offsetUs, closeTo(1500000, _frame));
      await t.tap(find.byKey(const ValueKey('graph_row_delete_d')));
      await t.pump();
      expect(h.posX.keyframes.any((k) => k.id == 'd'), isFalse);
      await t.tap(find.byKey(const ValueKey('graph_row_edit_a')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('graph_edit_out_x')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('graph_edit_cancel')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });

    testWidgets('percent parameters are typed in percent', (t) async {
      final h = await _pump(t);
      h.state.selectParameter(TransformParam.opacity);
      await t.tap(find.byKey(const ValueKey('graph_view_table')));
      await t.pump();
      expect(find.byKey(const ValueKey('graph_table_empty')), findsOneWidget);
      await t.ensureVisible(find.byKey(const ValueKey('graph_add_key')));
      await t.pump();
      await t.tap(find.byKey(const ValueKey('graph_add_key')));
      await t.pump();
      final id = h.clip.transform.opacityTrack.keyframes.single.id;
      await h.type('graph_row_value_$id', '40');
      expect(h.clip.transform.opacityTrack.keyframes.single.value,
          closeTo(0.4, 1e-9));
    });

    testWidgets('row semantics name the key (RU); locked is read only',
        (t) async {
      final h = await _pump(t, ru: true);
      await t.tap(find.byKey(const ValueKey('graph_view_table')));
      await t.pump();
      expect(h.data('graph_row_b').label, contains('Позиция X, ключ 2 из 5'));
      expect(h.data('graph_row_time_b').label, contains('ключ 2 из 5'));
      expect(h.data('graph_row_time_b').label, contains('Время, с'));
      expect(h.data('graph_row_interp_b').label, contains('Интерполяция'));
      expect(h.data('graph_row_interp_b').label, contains('ключ 2 из 5'));
      // Named once: Windows joins label and tooltip.
      final delete = h.data('graph_row_delete_b');
      expect(delete.tooltip, 'Удалить ключ, ключ 2 из 5');
      expect(delete.label, isEmpty);

      h.proj.toggleTrackLock('v1');
      await t.pump();
      expect(
          t
              .widget<TextField>(
                  find.byKey(const ValueKey('graph_row_time_b')))
              .readOnly,
          isTrue);
      expect(
          t
              .widget<IconButton>(
                  find.byKey(const ValueKey('graph_row_delete_b')))
              .onPressed,
          isNull);
    });
  });

  group('Stage 9.6.4 — live region', () {
    testWidgets('announces actions only, not hovering or rebuilds', (t) async {
      final h = await _pump(t);
      final region = h.data('graph_live_region');
      expect(region.flagsCollection.isLiveRegion, isTrue);
      expect(region.label, '');
      h.state.selectKey('a');
      await t.pump();
      final said = h.data('graph_live_region').label;
      expect(said, startsWith('Position X, key 1 of 5'));
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getTopLeft(
              find.byKey(const ValueKey('graph_canvas'))) +
          h.state.layout!.keys[1].position);
      await t.pump();
      expect(h.data('graph_live_region').label, said);
      // Toolbar actions are announced too.
      await t.tap(find.byKey(const ValueKey('graph_interp_linear')));
      await t.pump();
      expect(h.data('graph_live_region').label, contains('Linear'));
    });
  });

  group('Stage 9.6.4 — themes and languages', () {
    test('curve colours reach 3:1 on the graph in all 8 themes', () {
      for (final mode in AppThemeMode.values) {
        final c = buildVexumiTheme(themeMode: mode)
            .extension<VexumiPalette>()!;
        for (final p in kGraphParams) {
          final color = graphParamColor(c, p);
          expect(graphContrast(color, c.background), greaterThanOrEqualTo(3),
              reason: '$mode $p on background');
          expect(graphContrast(color, c.surface), greaterThanOrEqualTo(3),
              reason: '$mode $p on surface');
        }
      }
      expect(AppThemeMode.values, hasLength(8));
    });

    testWidgets('graph and table in 8 themes × RU/EN × wide/narrow',
        (t) async {
      final services = await _services(t);
      for (final theme in AppThemeMode.values) {
        for (final ru in [false, true]) {
          for (final compact in [false, true]) {
            final reason = '$theme ru=$ru compact=$compact';
            final h = await _pump(t,
                theme: theme,
                ru: ru,
                compact: compact,
                size: compact ? const Size(560, 360) : const Size(1400, 520),
                services: services);
            h.state.selectKey('a');
            await t.pump();
            expect(h.data('graph_sem_key_a').label,
                startsWith(ru ? 'Позиция X' : 'Position X'),
                reason: reason);
            expect(h.data('graph_sem_out_a').value, isNotEmpty,
                reason: reason);
            h.state.setTableMode(true);
            await t.pump();
            expect(find.byKey(const ValueKey('graph_row_a')), findsOneWidget,
                reason: reason);
            expect(t.takeException(), isNull, reason: reason);
          }
        }
      }
    });
  });
}
