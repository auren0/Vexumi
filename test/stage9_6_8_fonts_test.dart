import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';

void main() {
  test('only Google Sans (default) and JetBrains Mono are supported', () {
    expect(
      AppFontFamily.values,
      const [AppFontFamily.googleSans, AppFontFamily.jetbrainsMono],
    );
    expect(const SettingsState().fontFamily, AppFontFamily.googleSans);
    expect(
      buildVexumiTheme().textTheme.bodyMedium?.fontFamily,
      'Google Sans',
    );
    expect(
      buildVexumiTheme(fontFamily: AppFontFamily.jetbrainsMono)
          .textTheme
          .bodyMedium
          ?.fontFamily,
      'JetBrains Mono',
    );

    // Unknown or legacy saved values silently fall back to Google Sans.
    for (final legacy in [
      null,
      '',
      'system',
      'System Default',
      'roboto',
      'Inter',
      'Segoe UI',
    ]) {
      expect(
        AppFontFamily.fromStorage(legacy),
        AppFontFamily.googleSans,
        reason: 'legacy=$legacy',
      );
    }
    expect(
      AppFontFamily.fromStorage('google_sans'),
      AppFontFamily.googleSans,
    );
    expect(
      AppFontFamily.fromStorage('Google Sans'),
      AppFontFamily.googleSans,
    );
    expect(
      AppFontFamily.fromStorage('jetbrains_mono'),
      AppFontFamily.jetbrainsMono,
    );
    expect(
      AppFontFamily.fromStorage('JetBrains Mono'),
      AppFontFamily.jetbrainsMono,
    );
  });

  test('pubspec.yaml and assets/fonts only bundle Google Sans and JetBrains Mono', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final families = RegExp(r'^\s*-\s*family:\s*(.+)$', multiLine: true)
        .allMatches(pubspec)
        .map((m) => m.group(1)!.trim())
        .toList();
    expect(families, const ['Google Sans', 'JetBrains Mono']);

    final dirs = Directory('assets/fonts')
        .listSync()
        .whereType<Directory>()
        .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
        .toSet();
    expect(dirs, const {'GoogleSans', 'JetBrainsMono'});
  });

  testWidgets(
    'saved legacy font silently loads as Google Sans and Settings shows only 2 fonts across RU/EN and 8 themes',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('vexumi_fonts_');
      final cache = SqliteCacheService();
      await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
      cache.saveSetting('font_family', 'system');
      cache.saveSetting('ai_disabled', 'true');
      final engine = EngineController(
        initialWidth: 320,
        initialHeight: 180,
        cacheBudgetMb: 32,
      );
      addTearDown(() async {
        engine.dispose();
        cache.dispose();
        await tester.runAsync(() async {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
      });

      final container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          engineControllerProvider.overrideWithValue(engine),
        ],
      );
      addTearDown(container.dispose);

      expect(
        container.read(settingsProvider).fontFamily,
        AppFontFamily.googleSans,
      );

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      for (final lang in AppLanguage.values) {
        container.read(settingsProvider.notifier).setLanguage(lang);
        for (final mode in AppThemeMode.values) {
          container.read(settingsProvider.notifier).setThemeMode(mode);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: buildVexumiTheme(
                  themeMode: mode,
                  fontFamily: container.read(settingsProvider).fontFamily,
                ),
                home: const Scaffold(body: SettingsView()),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.scrollUntilVisible(
            find.text('JetBrains Mono'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();

          expect(find.text('Google Sans'), findsWidgets);
          expect(find.text('JetBrains Mono'), findsWidgets);
          expect(find.text('System Default'), findsNothing);
          expect(find.text('System (Системный)'), findsNothing);
          expect(tester.takeException(), isNull, reason: '${lang.name}/${mode.name}');
        }
      }
    },
  );
}
