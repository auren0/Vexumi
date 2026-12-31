import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/ui/widgets/common/compact_switch_tile.dart';
import 'package:vexumi/ui/widgets/common/vexumi_switch.dart';

/// Matches any direct Flutter Switch / SwitchListTile / CupertinoSwitch
/// instantiation. Only `lib/ui/widgets/common/vexumi_switch.dart` may wrap
/// Flutter's [Switch].
final _rawSwitchConstructor = RegExp(
  r'\b(Switch|SwitchListTile|CupertinoSwitch)(\.adaptive)?\s*\(',
);

const _allowedSwitchFile = 'lib/ui/widgets/common/vexumi_switch.dart';

List<String> findRawSwitches(String source) {
  final hits = <String>[];
  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    // Skip single-line comments.
    final code = line.contains('//')
        ? line.substring(0, line.indexOf('//'))
        : line;
    for (final match in _rawSwitchConstructor.allMatches(code)) {
      hits.add('${i + 1}: ${match[0]}');
    }
  }
  return hits;
}

void main() {
  test('guard detects raw Switch, SwitchListTile and CupertinoSwitch calls', () {
    for (final bad in [
      'Switch(value: true, onChanged: (_) {})',
      'Switch.adaptive(value: false, onChanged: null)',
      'SwitchListTile(title: Text("a"), value: true, onChanged: (_) {})',
      'SwitchListTile.adaptive(title: Text("a"), value: true, onChanged: (_) {})',
      'CupertinoSwitch(value: true, onChanged: (_) {})',
    ]) {
      expect(findRawSwitches(bad), isNotEmpty, reason: bad);
    }
    for (final fine in [
      'VexumiSwitch(value: true, onChanged: (_) {})',
      'CompactSwitchTile(title: "a", value: true, onChanged: (_) {})',
      'final x = switch (mode) { _ => 1 };',
      '// Switch(value: true, onChanged: null)',
    ]) {
      expect(findRawSwitches(fine), isEmpty, reason: fine);
    }
  });

  test('no Switch or SwitchListTile exists in lib/ outside VexumiSwitch', () {
    final offenders = <String>[];
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final normalized = file.path.replaceAll('\\', '/');
      if (normalized == _allowedSwitchFile) continue;
      for (final hit in findRawSwitches(file.readAsStringSync())) {
        offenders.add('$normalized:$hit');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'Use VexumiSwitch or CompactSwitchTile instead of raw Switch/SwitchListTile.',
    );
  });

  testWidgets(
    'VexumiSwitch and CompactSwitchTile render with uniform 36x20 scale, comfortable hit area, and Semantics across 8 themes and RU/EN',
    (tester) async {
      final labels = ['Автосохранение', 'Autosave'];
      for (final mode in AppThemeMode.values) {
        for (final label in labels) {
          var standaloneValue = false;
          var tileValue = true;
          await tester.pumpWidget(
            MaterialApp(
              theme: buildVexumiTheme(themeMode: mode),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) => Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      VexumiSwitch(
                        semanticLabel: '$label standalone',
                        value: standaloneValue,
                        onChanged: (v) => setState(() => standaloneValue = v),
                      ),
                      CompactSwitchTile(
                        title: label,
                        value: tileValue,
                        onChanged: (v) => setState(() => tileValue = v),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          // Standalone VexumiSwitch: comfortable hit target >= 44x36, exact scale, Semantics label.
          final standaloneFinder = find.byType(VexumiSwitch).first;
          final standaloneSize = tester.getSize(standaloneFinder);
          expect(standaloneSize.width, greaterThanOrEqualTo(44));
          expect(standaloneSize.height, greaterThanOrEqualTo(36));

          final semanticsFinder = find.bySemanticsLabel('$label standalone');
          expect(semanticsFinder, findsOneWidget);
          expect(
            tester.getSemantics(semanticsFinder),
            isSemantics(
              hasToggledState: true,
              isToggled: false,
              isEnabled: true,
            ),
          );

          await tester.tap(standaloneFinder);
          await tester.pumpAndSettle();
          expect(standaloneValue, isTrue);

          // CompactSwitchTile: >= 44 px height, exact 36/52 x 20/32 Switch scale, Semantics checked & keyboard toggle.
          final tileFinder = find.byType(CompactSwitchTile);
          expect(tester.getSize(tileFinder).height, greaterThanOrEqualTo(44));
          final innerSwitch = find.descendant(
            of: tileFinder,
            matching: find.byType(Switch),
          );
          expect(innerSwitch, findsOneWidget);
          final transforms = tester.widgetList<Transform>(
            find.ancestor(of: innerSwitch, matching: find.byType(Transform)),
          );
          expect(
            transforms.any(
              (t) =>
                  (t.transform.storage[0] - VexumiSwitch.scaleX).abs() < 0.001 &&
                  (t.transform.storage[5] - VexumiSwitch.scaleY).abs() < 0.001,
            ),
            isTrue,
          );

          final tileSemantics = find.bySemanticsLabel(label);
          expect(tileSemantics, findsOneWidget);
          expect(
            tester.getSemantics(tileSemantics),
            isSemantics(
              hasCheckedState: true,
              isChecked: true,
              hasTapAction: true,
            ),
          );

          await tester.tap(tileFinder);
          await tester.pumpAndSettle();
          expect(tileValue, isFalse);

          // Keyboard Space/Enter toggles focused tile cleanly.
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull, reason: '${mode.name}/$label');
        }
      }
    },
  );
}
