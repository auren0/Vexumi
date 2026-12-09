import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/main.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/editor_workspace.dart';
import 'package:vexumi/ui/shell/main_menu_screen.dart';
import 'package:vexumi/ui/widgets/common/audio_volume_control.dart';
import 'package:vexumi/ui/widgets/common/compact_switch_tile.dart';
import 'package:vexumi/ui/widgets/inspector/properties_panel.dart';

class _MemoryRepository extends ProjectRepository {
  _MemoryRepository(super.cache);

  final _saved = <String, VideoProject>{};

  @override
  Future<RecoveryCandidate?> checkCrashRecoveryCandidate() async => null;

  @override
  Future<void> markSessionActive() async {}

  @override
  Future<void> clearRecoveryFor(String id) async {}

  @override
  Future<VideoProject> saveProject(
    VideoProject project,
    String filePath,
  ) async => _saved[filePath] = project.copyWith(filePath: filePath);

  @override
  Future<VideoProject> loadProject(String filePath) async => _saved[filePath]!;
}

// The Windows bridge needs nodes reachable in traversal order as well as hit-test order.
List<String> _unlisted(WidgetTester tester) {
  final root = tester
      .binding
      .renderViews
      .single
      .owner!
      .semanticsOwner!
      .rootSemanticsNode!;
  final hit = <int, SemanticsNode>{};
  final traversal = <int>{};
  void visit(SemanticsNode node) {
    hit[node.id] = node;
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  void list(SemanticsNode node) {
    if (!traversal.add(node.id)) return;
    node
        .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)
        .forEach(list);
  }

  visit(root);
  list(root);
  return [
    for (final n in hit.values)
      if (!traversal.contains(n.id)) '${n.id}: ${n.getSemanticsData()}',
  ];
}

void main() {
  testWidgets('compact switch keeps one checked, keyboard-focusable node', (
    tester,
  ) async {
    final checked = ValueNotifier(false);
    final visible = ValueNotifier(true);
    final enabled = ValueNotifier(true);
    addTearDown(checked.dispose);
    addTearDown(visible.dispose);
    addTearDown(enabled.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: Listenable.merge([checked, visible, enabled]),
            builder: (_, _) => visible.value
                ? CompactSwitchTile(
                    title: 'Grayscale',
                    value: checked.value,
                    onChanged: enabled.value
                        ? (value) => checked.value = value
                        : null,
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );

    final node = find.bySemanticsLabel('Grayscale');
    expect(node, findsOneWidget);
    final originalId = tester.getSemantics(node).id;
    expect(
      tester.getSemantics(node),
      isSemantics(hasCheckedState: true, isChecked: false, hasTapAction: true),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.getSemantics(node), isSemantics(isFocused: true));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(checked.value, isTrue);
    expect(tester.getSemantics(node).id, originalId);
    expect(tester.getSemantics(node), isSemantics(isChecked: true));

    enabled.value = false;
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(node),
      isSemantics(isChecked: true, isEnabled: false, hasTapAction: false),
    );
    visible.value = false;
    await tester.pumpAndSettle();
    expect(node, findsNothing);
    visible.value = true;
    enabled.value = true;
    await tester.pumpAndSettle();
    expect(node, findsOneWidget);
    expect(
      tester.getSemantics(node),
      isSemantics(isChecked: true, isEnabled: true, hasTapAction: true),
    );
    expect(tester.takeException(), isNull);
  });

  group('Windows editor widget semantics', () {
    late Directory temporary;
    late SqliteCacheService cache;
    late ProviderContainer container;
    late ProjectNotifier project;
    late SettingsNotifier settings;
    final strings = AppStrings(AppLanguage.en);

    setUp(() async {
      temporary = Directory.systemTemp.createTempSync('vexumi_ax21_');
      cache = SqliteCacheService();
      await cache.init(overrideDirectory: temporary.path);
      container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider.overrideWithValue(_MemoryRepository(cache)),
        ],
      );
      settings = container.read(settingsProvider.notifier);
      project = container.read(projectProvider.notifier);
      settings.setLanguage(AppLanguage.en);
      settings.setAutosaveSeconds(15);
    });

    tearDown(() {
      container.dispose();
      cache.dispose();
      temporary.deleteSync(recursive: true);
    });

    Future<void> mount(WidgetTester tester, {bool openEditor = true}) async {
      tester.view.physicalSize = const Size(1440, 950);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const VexumiApp(),
        ),
      );
      await tester.pumpAndSettle();
      if (!openEditor) return;
      final creating = project.createAndOpenProject(name: 'AX project');
      await tester.pump();
      await creating;
      await tester.pumpAndSettle();
    }

    testWidgets(
      'welcome, create dialog and empty editor replace their semantics cleanly',
      (tester) async {
        expect(tester.binding.semanticsEnabled, isTrue);
        await mount(tester, openEditor: false);

        void expectWelcome() {
          expect(find.byType(MainMenuScreen), findsOneWidget);
          expect(find.byType(EditorWorkspace), findsNothing);
          expect(find.bySemanticsLabel(strings.backToMainMenu), findsNothing);
          expect(_unlisted(tester), isEmpty);
        }

        void expectEditor(String name) {
          expect(find.byType(EditorWorkspace), findsOneWidget);
          expect(find.byType(MainMenuScreen), findsNothing);
          expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
          expect(find.byType(TextField, skipOffstage: false), findsNothing);
          expect(find.text(name), findsOneWidget);
          expect(container.read(projectProvider).project.clips, isEmpty);
          expect(_unlisted(tester), isEmpty);
        }

        Future<void> create(String name) async {
          await tester.tap(find.text(strings.createProject).first);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsOneWidget);
          final nameInput = find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          );
          final editable = tester.widget<EditableText>(
            find.descendant(of: nameInput, matching: find.byType(EditableText)),
          );
          expect(editable.focusNode.hasPrimaryFocus, isTrue);
          await tester.enterText(nameInput, name);
          await tester.pump();
          expect(find.semantics.byValue(name).evaluate(), hasLength(1));
          await tester.tap(find.text(strings.create));
          await tester.pump();
          expect(find.byType(EditorWorkspace), findsNothing);
          await tester.pumpAndSettle();
          expect(find.semantics.byValue(name).evaluate(), isEmpty);
          expectEditor(name);
        }

        Future<void> returnToWelcome() async {
          await tester.tap(find.byTooltip(strings.backToMainMenu));
          await tester.pumpAndSettle();
          expectWelcome();
        }

        expectWelcome();
        await create('First empty project');
        final path = container.read(projectProvider).project.filePath!;
        await returnToWelcome();
        await create('Second empty project');
        await returnToWelcome();
        await project.openProject(path);
        await tester.pumpAndSettle();
        expectEditor('First empty project');
        await returnToWelcome();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'master dialog and monitor menu preserve slider actions and mute',
      (tester) async {
        await mount(tester);
        final audio = find.byType(AudioVolumeControl);
        final slider = find.descendant(
          of: audio,
          matching: find.byType(Slider),
        );
        await tester.tap(find.text('AX project'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(strings.masterVolume));
        await tester.pumpAndSettle();
        expect(
          find.semantics
              .byValue('Master Project Volume 100%')
              .evaluate()
              .single,
          isSemantics(hasDecreaseAction: true),
        );
        final masterId = find.semantics
            .byValue('Master Project Volume 100%')
            .evaluate()
            .single
            .id;
        await tester.tapAt(tester.getCenter(slider));
        await tester.pumpAndSettle();
        expect(
          container.read(projectProvider).project.masterVolume,
          closeTo(0.5, 0.03),
        );
        final currentNode = find.semantics
            .byValue(RegExp(r'^Master Project Volume [0-9]+%$'))
            .evaluate()
            .single;
        expect(currentNode.id, masterId);
        expect(
          currentNode,
          isSemantics(hasIncreaseAction: true, hasDecreaseAction: true),
        );
        await tester.tap(find.byTooltip(strings.muteAudio));
        await tester.pumpAndSettle();
        expect(container.read(projectProvider).project.masterMuted, isTrue);
        expect(
          find.semantics
              .byPredicate(
                (node) =>
                    node.getSemanticsData().tooltip == strings.unmuteAudio,
              )
              .evaluate(),
          hasLength(1),
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(strings.cancel));
        await tester.pumpAndSettle();
        expect(audio, findsNothing);

        final monitor = find.byTooltip(strings.monitorVolume);
        for (var i = 0; i < 2; i++) {
          await tester.tap(monitor);
          await tester.pumpAndSettle();
          expect(_unlisted(tester), isEmpty);
          expect(
            find.semantics
                .byValue(RegExp(r'^Preview Monitor Volume [0-9]+%$'))
                .evaluate()
                .single,
            isSemantics(hasDecreaseAction: true),
          );
          if (i == 0) {
            await tester.tapAt(tester.getCenter(slider));
            await tester.pumpAndSettle();
            expect(
              container.read(settingsProvider).monitorVolume,
              closeTo(0.5, 0.03),
            );
            expect(
              container.read(projectProvider).project.masterVolume,
              closeTo(0.5, 0.03),
            );
          }
          await tester.tap(
            find.byTooltip(i == 0 ? strings.muteAudio : strings.unmuteAudio),
          );
          await tester.pumpAndSettle();
          expect(container.read(settingsProvider).monitorMuted, i == 0);
          expect(container.read(projectProvider).project.masterMuted, isTrue);
          await tester.tap(monitor);
          await tester.pumpAndSettle();
          expect(audio, findsNothing);
        }
        expect(tester.takeException(), isNull);
        settings.setAutosaveEnabled(false);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'selection, AutoSave, theme and panel layout refresh semantics',
      (tester) async {
        await mount(tester);
        const clip = TimelineClip(
          id: 'ax-video',
          trackId: 'v1',
          kind: ClipKind.video,
          name: 'AX video clip',
          timelineStartUs: 0,
          durationUs: 2000000,
        );
        project.applyEditorCommand(AddClipCommand(clip));
        final playback = container.read(playbackProvider.notifier);
        playback.selectClip(clip.id);
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);
        expect(find.bySemanticsLabel(strings.transform), findsOneWidget);
        expect(find.byTooltip(strings.autosaveWaiting), findsOneWidget);
        final keyframe = find.byKey(const ValueKey('kf_diamond_posX'));
        await tester.tap(keyframe);
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer();
        await mouse.moveTo(tester.getCenter(keyframe));
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);
        await mouse.removePointer();
        await tester.pumpAndSettle();

        final positionSlider = find
            .descendant(
              of: find.byType(PropertiesPanel),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Slider && widget.min == -1 && widget.max == 1,
              ),
            )
            .first;
        final focusDetector = find.descendant(
          of: positionSlider,
          matching: find.byType(FocusableActionDetector),
        );
        final focusNode = tester
            .widget<FocusableActionDetector>(focusDetector)
            .focusNode!;
        final startingValue = tester.widget<Slider>(positionSlider).value;
        focusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(
          tester.widget<Slider>(positionSlider).value,
          greaterThan(startingValue),
        );
        expect(focusNode.hasFocus, isTrue);
        expect(_unlisted(tester), isEmpty);

        await tester.pump(const Duration(seconds: 15));
        await tester.pumpAndSettle();
        expect(
          container.read(projectProvider).autosaveStatus,
          AutosaveStatus.saved,
        );
        final saved = RegExp(RegExp.escape(strings.autosaveSaved));
        expect(find.bySemanticsLabel(saved), findsOneWidget);

        settings.updatePanelSizes(rightPanelWidth: 320);
        settings.setThemeMode(AppThemeMode.light);
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);
        expect(find.bySemanticsLabel(strings.transform), findsOneWidget);
        expect(find.bySemanticsLabel(saved), findsOneWidget);

        final propertiesScroll = find
            .descendant(
              of: find.byType(PropertiesPanel),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text(strings.grayscale),
          180,
          scrollable: propertiesScroll,
        );
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);
        await tester.tap(find.text(strings.grayscale));
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(find.bySemanticsLabel(strings.grayscale)),
          isSemantics(isChecked: true),
        );
        tester.state<ScrollableState>(propertiesScroll).position.jumpTo(0);
        await tester.pumpAndSettle();
        project.addTextClip(content: 'AX text clip');
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel(strings.textProperties), findsOneWidget);
        expect(_unlisted(tester), isEmpty);
        playback.selectClip(null);
        await tester.pumpAndSettle();
        expect(find.text(strings.selectClipHint), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (widget) => widget is Slider && widget.min == -1 && widget.max == 1,
            skipOffstage: false,
          ),
          findsNothing,
        );

        tester.view.physicalSize = const Size(1120, 850);
        await tester.pumpAndSettle();
        tester.view.physicalSize = const Size(1440, 950);
        playback.selectClip(clip.id);
        await tester.pumpAndSettle();
        expect(_unlisted(tester), isEmpty);
        expect(find.bySemanticsLabel(strings.transform), findsOneWidget);
        expect(tester.takeException(), isNull);
        settings.setAutosaveEnabled(false);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
