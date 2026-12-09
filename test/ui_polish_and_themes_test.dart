import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/main.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/editor_workspace.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';
import 'package:vexumi/ui/widgets/common/compact_switch_tile.dart';
import 'package:vexumi/ui/widgets/dialogs/export_dialog.dart';
import 'package:vexumi/ui/widgets/dialogs/publishing_center_dialog.dart';
import 'package:vexumi/ui/widgets/inspector/properties_panel.dart';

class _TestRepo extends ProjectRepository {
  _TestRepo(super.cache);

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
    'TopToolbar right-aligns Export flush to right edge across 920/1000/1120/1260/1600px with zero overflow and working Export/Publish dialogs',
    (WidgetTester tester) async {
      final tmp = Directory.systemTemp.createTempSync('vexumi_toolbar_test_');
      final cache = SqliteCacheService();
      await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
      final engine = EngineController(
        initialWidth: 320,
        initialHeight: 180,
        cacheBudgetMb: 32,
      );

      addTearDown(() async {
        tester.view.resetPhysicalSize();
        engine.dispose();
        cache.dispose();
        await tester.runAsync(() async {
          try {
            if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          } catch (_) {}
        });
      });

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sqliteCacheProvider.overrideWithValue(cache),
            projectRepositoryProvider.overrideWithValue(_TestRepo(cache)),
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
      container.read(settingsProvider.notifier).setLanguage(AppLanguage.en);
      await tester.runAsync(
        () => container
            .read(projectProvider.notifier)
            .createAndOpenProject(name: 'Toolbar Align'),
      );
      await tester.pump();
      expect(find.byType(EditorWorkspace), findsOneWidget);

      for (final width in [920.0, 1000.0, 1120.0, 1260.0, 1600.0]) {
        tester.view.physicalSize = Size(width, 900);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull,
            reason: 'No RenderFlex overflow at ${width.round()}px');

        final exportBtn = find.widgetWithText(FilledButton, 'Export');
        expect(exportBtn, findsOneWidget);
        final rect = tester.getRect(exportBtn);
        final trailingGap = width - rect.right;
        expect(
          trailingGap,
          inInclusiveRange(8.0, 12.5),
          reason:
              'Export button should sit 8-12px from right edge at ${width.round()}px, got $trailingGap',
        );
      }

      // Verify Export and Publish buttons open dialogs cleanly at 1440px
      tester.view.physicalSize = const Size(1440, 900);
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(OutlinedButton, 'Publish'));
      await tester.pumpAndSettle();
      expect(find.byType(PublishingCenterDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byType(PublishingCenterDialog))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, 'Export'));
      await tester.pumpAndSettle();
      expect(find.byType(ExportDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byType(ExportDialog))).pop();
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'All 8 themes switch live, persist across reload, use translucent non-black hover overlays, and polish PropertiesPanel tiles',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;

      final tmp = Directory.systemTemp.createTempSync('vexumi_themes_test_');
      final cache = SqliteCacheService();
      await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
      final engine = EngineController(
        initialWidth: 320,
        initialHeight: 180,
        cacheBudgetMb: 32,
      );

      addTearDown(() async {
        tester.view.resetPhysicalSize();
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
            projectRepositoryProvider.overrideWithValue(_TestRepo(cache)),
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
      // Default theme must remain Dark
      expect(container.read(settingsProvider).themeMode, AppThemeMode.dark);
      container.read(settingsProvider.notifier).setLanguage(AppLanguage.en);

      await tester.runAsync(
        () => container
            .read(projectProvider.notifier)
            .createAndOpenProject(name: 'Theme Audit'),
      );
      await tester.pump();
      container.read(projectProvider.notifier).addTextClip(content: 'Title');
      await tester.pump();

      // Verify all 8 themes exist and switch cleanly without errors
      expect(AppThemeMode.values.length, 8);
      for (final mode in AppThemeMode.values) {
        container.read(settingsProvider.notifier).setThemeMode(mode);
        await tester.pump();
        expect(tester.takeException(), isNull,
            reason: 'No FlutterError when switching to ${mode.name}');

        final palette = VexumiPalette.forMode(mode);
        final td = buildVexumiTheme(themeMode: mode);
        // Hover overlay must be translucent (never opaque black)
        expect(td.hoverColor.a, lessThan(0.5));
        expect(palette.selectedHoverOverlay.a, lessThan(0.5));
        expect(palette.selectedMutedHoverOverlay.a, lessThan(0.5));
        expect(cache.getSetting('theme_mode'), mode.storageKey);
      }

      // Verify persistence across reloadFromCache()
      container.read(settingsProvider.notifier).setThemeMode(AppThemeMode.nord);
      container.read(settingsProvider.notifier).reloadFromCache();
      expect(container.read(settingsProvider).themeMode, AppThemeMode.nord);
      await tester.pumpAndSettle();

      // Hover over selected media library filter chip ('All') -> keeps accent Material color
      final allChipText = find.text('All').first;
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(allChipText));
      await tester.pump();
      expect(tester.takeException(), isNull);

      final chipInkWell = tester.widget<InkWell>(
        find.ancestor(of: allChipText, matching: find.byType(InkWell)).first,
      );
      final chipMaterial = tester.widget<Material>(
        find.ancestor(of: allChipText, matching: find.byType(Material)).first,
      );
      expect(chipMaterial.color, VexumiPalette.nord.primary);
      expect(chipInkWell.hoverColor, VexumiPalette.nord.selectedHoverOverlay);
      expect(chipInkWell.hoverColor!.a, lessThan(0.5));

      // Verify Properties tiles keep full-size rows and rounded surfaces.
      final propSwitches = find.descendant(
        of: find.byType(PropertiesPanel),
        matching: find.byType(CompactSwitchTile),
      );
      expect(propSwitches, findsWidgets);
      final tileFinder = find.descendant(
        of: propSwitches.first, matching: find.byType(ListTile),
      );
      final tile = tester.widget<ListTile>(tileFinder);
      expect(tile.contentPadding, isNot(EdgeInsets.zero));
      expect(tile.shape, isA<RoundedRectangleBorder>());
      expect(tester.getSize(tileFinder).height, greaterThanOrEqualTo(44));
      // Scroll PropertiesPanel to verify the Grayscale tile as well.
      final propList = find.descendant(
        of: find.byType(PropertiesPanel),
        matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(find.text('Grayscale'), 140,
          scrollable: propList);
      await tester.pumpAndSettle();
      expect(find.text('Grayscale'), findsOneWidget);
      final grayRow = find.ancestor(
        of: find.text('Grayscale'),
        matching: find.byType(ListTile),
      );
      expect(tester.getSize(grayRow).height, greaterThanOrEqualTo(44));
      expect(find.descendant(of: grayRow, matching: find.byType(Switch)), findsOneWidget);

      // Open SettingsDialog and verify all 8 theme cards render without overflow
      showDialog<void>(
        context: tester.element(find.byType(EditorWorkspace)),
        builder: (_) => const SettingsDialog(),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SettingsView), findsOneWidget);
      expect(find.text('Midnight Blue'), findsOneWidget);
      expect(find.text('Graphite'), findsOneWidget);
      expect(find.text('Nord'), findsOneWidget);
      expect(find.text('Violet'), findsOneWidget);
      expect(find.text('Emerald'), findsOneWidget);
      expect(tester.takeException(), isNull);

      Navigator.of(tester.element(find.byType(SettingsDialog))).pop();
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
