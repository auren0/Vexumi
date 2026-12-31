import 'dart:io';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/main.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/native/window_drop_service.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/editor_workspace.dart';
import 'package:vexumi/ui/shell/main_menu_screen.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';
import 'package:vexumi/ui/widgets/ai/vexumi_ai_panel.dart';
import 'package:vexumi/ui/widgets/common/compact_switch_tile.dart';
import 'package:vexumi/ui/widgets/inspector/properties_panel.dart';
import 'package:vexumi/ui/widgets/dialogs/publishing_center_dialog.dart';
import 'package:vexumi/ui/widgets/dialogs/recent_projects_dialog.dart';

class _InMemoryTestRepository extends ProjectRepository {
  _InMemoryTestRepository(super.cache);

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
  testWidgets(
      'App starts on MainMenuScreen, manages projects, switches to EditorWorkspace & back',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final tmp = Directory.systemTemp.createTempSync('vexumi_ui_desktop_');
    final cache = SqliteCacheService();
    await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
    cache.saveSetting('ai_disabled', 'false');
    final engine = EngineController(
        initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

    addTearDown(() async {
      engine.dispose();
      cache.dispose();
      await tester.runAsync(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider
              .overrideWithValue(_InMemoryTestRepository(cache)),
          engineControllerProvider.overrideWithValue(engine),
        ],
        child: const VexumiApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final container = ProviderScope.containerOf(
      tester.element(find.byType(VexumiApp)),
    );

    // Verify defaults: Dark theme & Google Sans font & MainMenuScreen open
    expect(container.read(settingsProvider).themeMode, AppThemeMode.dark);
    expect(container.read(settingsProvider).fontFamily, AppFontFamily.googleSans);
    expect(find.byType(MainMenuScreen), findsOneWidget);
    expect(find.byType(EditorWorkspace), findsNothing);

    container.read(settingsProvider.notifier).setLanguage(AppLanguage.en);
    await tester.pump();
    expect(find.text('No projects yet'), findsOneWidget);

    // Create a project and open EditorWorkspace
    await tester.runAsync(() => container
        .read(projectProvider.notifier)
        .createAndOpenProject(name: 'Promo Cut'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(EditorWorkspace), findsOneWidget);
    expect(find.text('Promo Cut'), findsOneWidget);
    expect(find.text('Export'), findsOneWidget);
    expect(find.text('Import Media'), findsOneWidget);

    // Add text clip & verify inspector and undo/redo
    container.read(projectProvider.notifier).addTextClip(content: 'UI Title');
    await tester.pump();
    expect(container.read(projectProvider).project.clips.length, 1);
    expect(container.read(projectProvider).canUndo, true);
    expect(find.text('Text Properties'), findsOneWidget);
    final propertiesScroll = find.descendant(
      of: find.byType(PropertiesPanel),
      matching: find.byType(Scrollable),
    ).first;
    await tester.scrollUntilVisible(find.text('Transform'), 140,
        scrollable: propertiesScroll);
    expect(find.text('Transform'), findsOneWidget);
    tester.state<ScrollableState>(propertiesScroll).position.jumpTo(0);
    await tester.pump();

    // Ensure typing 's' and space into Inspector TextField does not trigger Split or Play shortcuts
    await tester.tap(find.byType(TextField));
    await tester.pump();
    container.read(playbackProvider.notifier).seekUs(1000000);
    await tester.enterText(find.byType(TextField), 'New Title Text');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(container.read(projectProvider).project.clips.length, 1);
    expect(container.read(playbackProvider).isPlaying, false);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();

    container.read(projectProvider.notifier).undo();
    await tester.pump();
    expect(container.read(projectProvider).project.clips.length, 1);
    expect(container.read(projectProvider).project.clips.first.textData?.content,
        'UI Title');

    container.read(projectProvider.notifier).undo();
    await tester.pump();
    expect(container.read(projectProvider).project.clips, isEmpty);

    container.read(projectProvider.notifier).redo();
    await tester.pump();
    expect(container.read(projectProvider).project.clips.length, 1);

    // Return to Main Menu via back button and verify saved project card is shown
    await tester.runAsync(
        () => container.read(projectProvider.notifier).returnToMainMenu());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(MainMenuScreen), findsOneWidget);
    expect(find.text('Promo Cut'), findsOneWidget);

    // Stage 2: Create project folders, move project into folder, and delete folder safely
    final folder =
        container.read(projectProvider.notifier).createFolder('Для TikTok');
    await tester.pump();
    expect(find.text('Для TikTok'), findsWidgets);

    final promoEntry = container.read(projectProvider).recentProjects.first;
    container
        .read(projectProvider.notifier)
        .moveProjectToFolder(promoEntry.id, folder.id);
    await tester.pump();
    expect(
      container.read(projectProvider).recentProjects.first.folderId,
      folder.id,
    );

    container.read(projectProvider.notifier).deleteFolder(folder.id);
    await tester.pump();
    expect(container.read(projectProvider).projectFolders, isEmpty);
    expect(
      container.read(projectProvider).recentProjects.first.folderId,
      isNull,
    );
    expect(find.text('Promo Cut'), findsOneWidget);

    // Stage 3-5: Vexumi AI natural-language prompt -> Action Plan -> Execute -> Undo
    await tester.runAsync(() =>
        container.read(projectProvider.notifier).openProject(promoEntry.filePath));
    await tester.pump();
    container
        .read(vexumiAiProvider.notifier)
        .submitNaturalLanguagePrompt('Добавь субтитры на русском языке');
    expect(container.read(vexumiAiProvider).pendingPlan, isNotNull);
    expect(container.read(vexumiAiProvider).pendingPlan!.operationKind,
        'subtitles');
    await tester.runAsync(() =>
        container.read(vexumiAiProvider.notifier).confirmAndExecutePendingPlan());
    await tester.pump();
    // No ASR backend is configured in this test environment. The app must
    // explain that instead of inventing a transcript or adding fake clips.
    expect(container.read(projectProvider).project.clips.length, 1);
    expect(container.read(vexumiAiProvider).notice, isNotNull);

    // Stage 1: Windows Explorer Drag-and-Drop & unsupported format error handling
    await tester.runAsync(() => container
        .read(windowDropProvider.notifier)
        .simulateDrop(['C:/unsupported_archive.zip'], const Offset(100, 100)));
    await tester.pump();
    expect(container.read(projectProvider).errorBanner, isNotNull);
    container.read(projectProvider.notifier).clearErrorBanner();

    // Switch themes (Dark -> Light -> OLED) and verify blue palette (no purple)
    for (final mode in AppThemeMode.values) {
      final td = buildVexumiTheme(
        themeMode: mode,
        fontFamily: AppFontFamily.googleSans,
      );
      expect((td.colorScheme.secondary.b * 255).round(),
          greaterThan((td.colorScheme.secondary.r * 255).round()));
      expect(td.textTheme.bodyMedium?.fontFamily, 'Google Sans');

      // Hover tokens must never be an opaque black overlay.
      final iconOverlay = td.iconButtonTheme.style?.overlayColor
          ?.resolve({WidgetState.hovered});
      expect(iconOverlay, isNotNull);
      expect(iconOverlay, isNot(Colors.black));
      final filledOverlay = td.filledButtonTheme.style?.overlayColor
          ?.resolve({WidgetState.hovered});
      expect(filledOverlay, isNotNull);
      expect(filledOverlay, isNot(Colors.black));
    }
    container.read(settingsProvider.notifier).setThemeMode(AppThemeMode.light);
    await tester.pump();
    expect(VexumiColors.background, VexumiPalette.light.background);

    container.read(settingsProvider.notifier).setThemeMode(AppThemeMode.oled);
    await tester.pump();
    expect(VexumiColors.background, const Color(0xFF000000));

    container
        .read(settingsProvider.notifier)
        .setFontFamily(AppFontFamily.googleSans);
    await tester.pump();
    expect(container.read(settingsProvider).fontFamily.fontFamilyName,
        'Google Sans');

    container
        .read(settingsProvider.notifier)
        .setFontFamily(AppFontFamily.jetbrainsMono);
    await tester.pump();
    expect(container.read(settingsProvider).fontFamily.fontFamilyName,
        'JetBrains Mono');

    // Panel resizing & reset
    container.read(settingsProvider.notifier).updatePanelSizes(
          leftPanelWidth: 340,
          rightPanelWidth: 330,
          timelineHeight: 250,
          persist: true,
        );
    expect(cache.getSetting('left_panel_width'), '340.0');
    container.read(settingsProvider.notifier).resetPanelSizes();
    expect(container.read(settingsProvider).leftPanelWidth,
        SettingsState.defaultLeftPanelWidth);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Compact mobile layout switches tabs without overflow',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final tmp = Directory.systemTemp.createTempSync('vexumi_ui_mobile_');
    final cache = SqliteCacheService();
    await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
    final engine = EngineController(
        initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

    addTearDown(() async {
      engine.dispose();
      cache.dispose();
      await tester.runAsync(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider
              .overrideWithValue(_InMemoryTestRepository(cache)),
          engineControllerProvider.overrideWithValue(engine),
        ],
        child: const VexumiApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final container = ProviderScope.containerOf(
      tester.element(find.byType(VexumiApp)),
    );
    container.read(projectProvider.notifier).addTextClip(content: 'Mobile Title');
    await tester.pump();

    expect(find.byType(NavigationBar), findsOneWidget);
    await tester.tap(find.byIcon(FluentIcons.folder_20_regular));
    await tester.pump();
    await tester.tap(find.byIcon(FluentIcons.options_20_regular));
    await tester.pump();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
      'Regression: ListTile, SwitchListTile, CheckboxListTile & InkWell have valid Material ancestors across all screens and themes',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final tmp = Directory.systemTemp.createTempSync('vexumi_ui_material_');
    final cache = SqliteCacheService();
    await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
    cache.saveSetting('ai_disabled', 'false');
    final engine = EngineController(
        initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

    addTearDown(() async {
      engine.dispose();
      cache.dispose();
      await tester.runAsync(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider
              .overrideWithValue(_InMemoryTestRepository(cache)),
          engineControllerProvider.overrideWithValue(engine),
        ],
        child: const VexumiApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(VexumiApp)),
    );
    container.read(settingsProvider.notifier).setLanguage(AppLanguage.en);
    await tester.pump();

    // 1. Navigate to Settings in MainMenuScreen and enable cloud AI provider
    //    so the SwitchListTile inside _SettingsSectionCard is built.
    container
        .read(vexumiAiProvider.notifier)
        .setProviderKind(AiProviderKind.openAiCompatible);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsView), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Scroll SettingsView so _AiSettingsSection CompactSwitchTile and _PlatformOAuthBox build
    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.byType(CompactSwitchTile), findsWidgets);
    expect(tester.takeException(), isNull);

    // Verify across Dark, Light, and OLED themes
    for (final mode in AppThemeMode.values) {
      container.read(settingsProvider.notifier).setThemeMode(mode);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    // 2. Open EditorWorkspace with a text clip and test VexumiAiPanel sub-tabs (0, 1, 2)
    await tester.runAsync(() => container
        .read(projectProvider.notifier)
        .createAndOpenProject(name: 'Material Check'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(EditorWorkspace), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Add a text clip so PropertiesPanel builds compact switches.
    container.read(projectProvider.notifier).addTextClip(content: 'Check Tile');
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Switch right panel to Vexumi AI panel
    container.read(settingsProvider.notifier).setShowAiPanel(true);
    await tester.pump();
    expect(find.byType(VexumiAiPanel), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Sub-tab 1: Auto Clips has compact switches.
    await tester.tap(find.text('Auto Clips'));
    await tester.pump();
    expect(find.byType(CompactSwitchTile), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.drag(
      find.descendant(
        of: find.byType(VexumiAiPanel),
        matching: find.byType(ListView),
      ),
      const Offset(0, -250),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Sub-tab 2: Reframe & Audio has a compact switch and music tiles.
    await tester.tap(find.text('Reframe & Audio'));
    await tester.pump();
    expect(find.byType(CompactSwitchTile), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.drag(
      find.descendant(
        of: find.byType(VexumiAiPanel),
        matching: find.byType(ListView),
      ),
      const Offset(0, -350),
    );
    await tester.pump();
    expect(find.byType(ListTile), findsWidgets);
    expect(tester.takeException(), isNull);

    // 3. Switch LeftBrowserPanel tabs (Text, Effects, Transitions ListTiles)
    await tester.tap(find.text('Text').first);
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Effects').first);
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Transitions').first);
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 4. Open PublishingCenterDialog (CheckboxListTile) & RecentProjectsDialog (ListTile)
    final navContext = tester.element(find.byType(EditorWorkspace));
    showDialog<void>(
      context: navContext,
      builder: (_) => const PublishingCenterDialog(),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsOneWidget);
    expect(tester.takeException(), isNull);
    Navigator.of(navContext).pop();
    await tester.pumpAndSettle();

    showDialog<void>(
      context: navContext,
      builder: (_) => const RecentProjectsDialog(),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsWidgets);
    expect(tester.takeException(), isNull);
    Navigator.of(navContext).pop();
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
