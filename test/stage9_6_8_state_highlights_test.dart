import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/ui/widgets/common/vexumi_controls.dart';

void main() {
  testWidgets(
    'VexumiSegmentedToggle keeps rounded highlight strictly inside capsule across 8 themes and RU/EN',
    (tester) async {
      for (final lang in AppLanguage.values) {
        final s = AppStrings(lang);
        for (final mode in AppThemeMode.values) {
          var isGrid = true;
          await tester.pumpWidget(
            MaterialApp(
              theme: buildVexumiTheme(themeMode: mode),
              themeAnimationDuration: Duration.zero,
              home: Scaffold(
                body: Center(
                  child: StatefulBuilder(
                    builder: (context, setState) => VexumiSegmentedToggle<bool>(
                      value: isGrid,
                      options: [
                        VexumiSegmentOption(
                          value: true,
                          icon: FluentIcons.grid_20_regular,
                          selectedIcon: FluentIcons.grid_20_filled,
                          tooltip: s.gridView,
                          itemKey: const ValueKey('seg_grid'),
                        ),
                        VexumiSegmentOption(
                          value: false,
                          icon: FluentIcons.apps_list_20_regular,
                          selectedIcon: FluentIcons.apps_list_20_filled,
                          tooltip: s.listView,
                          itemKey: const ValueKey('seg_list'),
                        ),
                      ],
                      onChanged: (v) => setState(() => isGrid = v),
                    ),
                  ),
                ),
              ),
            ),
          );

          final toggleFinder = find.byType(VexumiSegmentedToggle<bool>);
          final outerRect = tester.getRect(toggleFinder);
          expect(
            find.descendant(
              of: toggleFinder,
              matching: find.byType(IconButton),
            ),
            findsNothing,
          );

          final gridInk = find.byKey(const ValueKey('seg_grid'));
          final listInk = find.byKey(const ValueKey('seg_list'));
          final gridRect = tester.getRect(gridInk);
          final listRect = tester.getRect(listInk);

          // Highlights must stay strictly inside the outer capsule with inset.
          expect(gridRect.top, greaterThanOrEqualTo(outerRect.top + 2));
          expect(gridRect.bottom, lessThanOrEqualTo(outerRect.bottom - 2));
          expect(gridRect.left, greaterThanOrEqualTo(outerRect.left + 2));
          expect(listRect.right, lessThanOrEqualTo(outerRect.right - 2));

          // Segment surfaces must use RoundedRectangleBorder with anti-alias clipping.
          final gridMat = tester.widget<Material>(
            find.ancestor(of: gridInk, matching: find.byType(Material)).first,
          );
          expect(gridMat.shape, isA<RoundedRectangleBorder>());
          expect(gridMat.clipBehavior, Clip.antiAlias);
          expect(gridMat.color, VexumiPalette.forMode(mode).primaryMuted);

          // Semantics label and selected state preserved.
          final gridSem = find.bySemanticsLabel(s.gridView);
          final listSem = find.bySemanticsLabel(s.listView);
          expect(
            tester.getSemantics(gridSem),
            isSemantics(isButton: true, isSelected: true, hasTapAction: true),
          );
          expect(
            tester.getSemantics(listSem),
            isSemantics(isButton: true, isSelected: false, hasTapAction: true),
          );

          // Hover + tap transitions cleanly without exceptions.
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: listRect.center);
          await tester.pump();
          await tester.tap(listInk);
          await tester.pumpAndSettle();
          await mouse.removePointer();

          expect(isGrid, isFalse);
          expect(
            tester.getSemantics(listSem),
            isSemantics(isButton: true, isSelected: true, hasTapAction: true),
          );
          expect(tester.takeException(), isNull, reason: '${lang.name}/${mode.name}');
        }
      }
    },
  );

  testWidgets(
    'VexumiDropdown applies rounded borderRadius and internal padding across 8 themes and RU/EN',
    (tester) async {
      for (final lang in AppLanguage.values) {
        final s = AppStrings(lang);
        for (final mode in AppThemeMode.values) {
          var selected = 'modified';
          await tester.pumpWidget(
            MaterialApp(
              theme: buildVexumiTheme(themeMode: mode),
              themeAnimationDuration: Duration.zero,
              home: Scaffold(
                body: Center(
                  child: StatefulBuilder(
                    builder: (context, setState) => VexumiDropdown<String>(
                      value: selected,
                      icon: const Padding(
                        padding: EdgeInsets.only(left: 8),
                        child: Icon(FluentIcons.arrow_sort_20_regular, size: 16),
                      ),
                      items: [
                        DropdownMenuItem(
                          value: 'modified',
                          child: Text(s.sortByModified),
                        ),
                        DropdownMenuItem(
                          value: 'created',
                          child: Text(s.sortByCreated),
                        ),
                        DropdownMenuItem(
                          value: 'name',
                          child: Text(s.sortByName),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => selected = v);
                      },
                    ),
                  ),
                ),
              ),
            ),
          );

          final dropdownFinder = find.byType(DropdownButton<String>);
          final dropdown = tester.widget<DropdownButton<String>>(dropdownFinder);
          final expectedRadius = BorderRadius.circular(VexumiSpacing.radiusSm + 2);
          expect(dropdown.borderRadius, expectedRadius);
          expect(dropdown.focusColor, VexumiPalette.forMode(mode).focusOverlay);
          expect(
            (dropdown.padding as EdgeInsets).horizontal,
            greaterThanOrEqualTo(24),
          );

          // Hover updates the outer Material cleanly within the rounded border.
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: tester.getCenter(dropdownFinder));
          await tester.pump();
          final mat = tester.widget<Material>(
            find
                .ancestor(of: dropdownFinder, matching: find.byType(Material))
                .first,
          );
          expect(mat.clipBehavior, Clip.antiAlias);
          expect(mat.shape, isA<RoundedRectangleBorder>());
          expect(
            mat.color,
            Color.alphaBlend(
              VexumiPalette.forMode(mode).hoverOverlay,
              VexumiPalette.forMode(mode).surface,
            ),
          );
          await mouse.removePointer();
          await tester.pump();

          // Open and select another item.
          await tester.tap(dropdownFinder);
          await tester.pumpAndSettle();
          await tester.tap(find.text(s.sortByName).last);
          await tester.pumpAndSettle();
          expect(selected, 'name');
          expect(tester.takeException(), isNull, reason: '${lang.name}/${mode.name}');
        }
      }
    },
  );

  testWidgets(
    'VexumiSelectablePill and theme button/chip/menu styles enforce rounded highlights and inner padding in all 8 themes',
    (tester) async {
      for (final mode in AppThemeMode.values) {
        final theme = buildVexumiTheme(themeMode: mode);
        final p = VexumiPalette.forMode(mode);

        // Theme-level checks for uniform rounded shapes and comfortable padding.
        expect(
          theme.iconButtonTheme.style?.shape?.resolve(const {}),
          isA<RoundedRectangleBorder>(),
        );
        expect(
          theme.textButtonTheme.style?.shape?.resolve(const {}),
          isA<RoundedRectangleBorder>(),
        );
        expect(
          (theme.filledButtonTheme.style?.padding?.resolve(const {})
                  as EdgeInsets)
              .horizontal,
          greaterThanOrEqualTo(24),
        );
        expect(
          (theme.outlinedButtonTheme.style?.padding?.resolve(const {})
                  as EdgeInsets)
              .horizontal,
          greaterThanOrEqualTo(24),
        );
        expect(
          (theme.textButtonTheme.style?.padding?.resolve(const {})
                  as EdgeInsets)
              .horizontal,
          greaterThanOrEqualTo(20),
        );
        expect(
          (theme.segmentedButtonTheme.style?.padding?.resolve(const {})
                  as EdgeInsets)
              .horizontal,
          greaterThanOrEqualTo(16),
        );
        expect(
          theme.menuButtonTheme.style?.shape?.resolve(const {}),
          isA<RoundedRectangleBorder>(),
        );
        expect(
          (theme.chipTheme.padding as EdgeInsets).horizontal,
          greaterThanOrEqualTo(16),
        );
        expect(theme.popupMenuTheme.menuPadding, isNotNull);

        var active = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            themeAnimationDuration: Duration.zero,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => Wrap(
                  spacing: 8,
                  children: [
                    VexumiSelectablePill(
                      selected: active,
                      onTap: () => setState(() => active = !active),
                      semanticLabel: 'Mode',
                      excludeChildSemantics: true,
                      child: const Text('Mode'),
                    ),
                    ChoiceChip(
                      label: const Text('Filter'),
                      selected: active,
                      onSelected: (v) => setState(() => active = v),
                    ),
                    TextButton(onPressed: () {}, child: const Text('Action')),
                  ],
                ),
              ),
            ),
          ),
        );

        final pillInk = find.descendant(
          of: find.byType(VexumiSelectablePill),
          matching: find.byType(InkWell),
        );
        final inkWidget = tester.widget<InkWell>(pillInk);
        expect(inkWidget.borderRadius, BorderRadius.circular(VexumiSpacing.radiusSm));
        expect(inkWidget.focusColor, p.focusOverlay);

        await tester.tap(pillInk);
        await tester.pumpAndSettle();
        expect(active, isTrue);

        final pillMat = tester.widget<Material>(
          find.ancestor(of: pillInk, matching: find.byType(Material)).first,
        );
        expect(pillMat.color, p.primaryMuted);
        expect(pillMat.clipBehavior, Clip.antiAlias);
        expect(tester.takeException(), isNull, reason: mode.name);
      }
    },
  );
}
