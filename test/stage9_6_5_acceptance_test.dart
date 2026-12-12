// Stage 9.6.5 — regressions for the defects found on a live Windows window
// (MSAA / UI Automation) during acceptance of stage 9.6.
import 'dart:convert';
import 'dart:io';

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

Future<(ProviderContainer, GraphEditorPanelState)> _pump(
    WidgetTester tester) async {
  tester.view.physicalSize = const Size(1400, 520);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  final tmp = Directory.systemTemp.createTempSync('vexumi_s965_');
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
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(_NoopRepo(cache)),
      engineControllerProvider.overrideWithValue(engine),
    ],
    child: MaterialApp(
      theme: buildVexumiTheme(themeMode: AppThemeMode.dark),
      home: const Scaffold(body: TimelinePanel(isCompact: false)),
    ),
  ));
  await tester.pump();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(TimelinePanel)));
  container.read(settingsProvider.notifier)
    ..setLanguage(AppLanguage.en)
    ..setAutosaveEnabled(false);
  container.read(projectProvider.notifier).applyEditorCommand(AddClipCommand(
        const TimelineClip(
          id: 'c1',
          trackId: 'v1',
          kind: ClipKind.video,
          name: 'Clip',
          assetId: 'asset-1',
          timelineStartUs: 0,
          durationUs: 4000000,
          sourceInUs: 0,
          maxSourceDurationUs: 20000000,
          transform: ClipTransform(
            posXTrack: KeyframeTrack(keyframes: [
              KeyframePoint(id: 'a', offsetUs: 0, value: 0.1),
              KeyframePoint(id: 'b', offsetUs: 1000000, value: 0.4),
            ]),
          ),
        ),
      ));
  container.read(playbackProvider.notifier)
    ..setZoom(200)
    ..selectClip('c1');
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('timeline_mode_graph')));
  await tester.pump();
  await tester.pump();
  return (
    container,
    tester.state<GraphEditorPanelState>(find.byType(GraphEditorPanel))
  );
}

final _windows = TargetPlatformVariant.only(TargetPlatform.windows);

Key? _focusedFieldKey() => FocusManager.instance.primaryFocus?.context
    ?.findAncestorWidgetOfExactType<TextField>()
    ?.key;

void main() {
  testWidgets('results are sent to Windows as announcements', (t) async {
    final (_, state) = await _pump(t);
    t.takeAnnouncements();
    // Moving the cursor moves focus to the key node: nothing extra is spoken.
    state.selectKey('b');
    await t.pump();
    expect(t.takeAnnouncements(), isEmpty);
    state.setInterpolation(KeyframeInterpolation.hold);
    await t.pump();
    final said = t.takeAnnouncements();
    expect(said, hasLength(1));
    expect(said.single.message, startsWith('Changed. Position X, key 2 of 2'));
    // A rebuild does not repeat it.
    await t.pump(const Duration(seconds: 1));
    expect(t.takeAnnouncements(), isEmpty);
  }, variant: _windows);

  testWidgets('status line has its own node', (t) async {
    await _pump(t);
    final status =
        t.getSemantics(find.byKey(const ValueKey('graph_status')));
    expect(status.label, startsWith('Drag keys'));
    expect(status.rect.height, lessThan(30),
        reason: 'the text must not name the whole panel');
  });

  testWidgets('toolbar buttons are named once', (t) async {
    await _pump(t);
    for (final key in [
      'graph_add_key',
      'graph_delete_keys',
      'graph_fit',
      'graph_keyboard_help',
    ]) {
      final data =
          t.getSemantics(find.byKey(ValueKey(key))).getSemanticsData();
      expect(data.tooltip, isNotEmpty, reason: key);
      expect(data.label, isEmpty, reason: key);
    }
  });

  testWidgets('table: Enter keeps focus, Tab stays in the rows', (t) async {
    final (container, state) = await _pump(t);
    state.setTableMode(true);
    await t.pump();
    const field = ValueKey('graph_row_value_a');
    await t.enterText(find.byKey(field), '0.7');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    await t.pump();
    expect(
        container
            .read(projectProvider)
            .project
            .clipById('c1')!
            .transform
            .posXTrack
            .keyframes
            .first
            .value,
        closeTo(0.7, 1e-9));
    expect(_focusedFieldKey(), field);

    // value → interpolation → tangents → edit → insert → delete → next row.
    for (var i = 0; i < 6; i++) {
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pump();
    }
    expect(_focusedFieldKey(), const ValueKey('graph_row_time_b'));
  });

  testWidgets('a toolbar click keeps keyboard editing in the graph', (t) async {
    final (container, state) = await _pump(t);
    List<KeyframePoint> keys() => container
        .read(projectProvider)
        .project
        .clipById('c1')!
        .transform
        .posXTrack
        .keyframes;
    await t.tapAt(t.getTopLeft(find.byKey(const ValueKey('graph_canvas'))) +
        const Offset(300, 10));
    await t.pump(const Duration(milliseconds: 400));
    state.selectKey('b');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('graph_interp_hold')));
    await t.pump();
    expect(keys().last.interpolation, KeyframeInterpolation.hold);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await t.pump();
    expect(keys().last.value, greaterThan(0.4));
  });
  testWidgets('a key drag rebuilds the graph, not the timeline around it',
      (t) async {
    final (container, _) = await _pump(t);
    final notifier = container.read(projectProvider.notifier);
    final rebuilt = <Type>[];
    Future<void> step(double value) async {
      final clip = container.read(projectProvider).project.clipById('c1')!;
      notifier.updateKeyframeGesture(clip.copyWith(
          transform: clip.transform.copyWith(
              posXTrack: KeyframeTrack(keyframes: [
        clip.transform.posXTrack.keyframes.first,
        clip.transform.posXTrack.keyframes.last.copyWith(value: value),
      ]))));
      await t.pump();
    }

    expect(notifier.beginKeyframeGesture('c1'), isTrue);
    debugOnRebuildDirtyWidget = (e, _) => rebuilt.add(e.widget.runtimeType);
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    await step(0.5);
    await step(0.6);
    expect(rebuilt, contains(GraphEditorPanel));
    expect(rebuilt, isNot(contains(TimelinePanel)));
    rebuilt.clear();
    notifier.commitKeyframeGesture();
    await t.pump();
    debugOnRebuildDirtyWidget = null;
    expect(rebuilt, contains(TimelinePanel));
  });
  test('a project saved before stage 9.6 is read and written unchanged', () {
    // Field set of the 9.1 format: no tangents, no bezier.
    const keys = [
      {'id': 'k1', 'offsetUs': 0, 'value': -0.2, 'interpolation': 'ease_in'},
      {
        'id': 'k2',
        'offsetUs': 1000000,
        'value': 0.3,
        'interpolation': 'ease_in_out'
      },
      {'id': 'k3', 'offsetUs': 2000000, 'value': 0.0, 'interpolation': 'hold'},
      {'id': 'k4', 'offsetUs': 3000000, 'value': 0.4, 'interpolation': 'linear'},
    ];
    const track = {'enabled': true, 'keyframes': keys};
    final read = KeyframeTrack.fromJson(
        jsonDecode(jsonEncode(track)) as Map<String, dynamic>);
    expect(jsonEncode(read.toJson()), jsonEncode(track));
  });
}
