import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// CLAUDE.md: no zero padding on list tiles.
final _tile = RegExp(
  r'\b(ListTile|SwitchListTile|CheckboxListTile|RadioListTile|ExpansionTile|'
  r'ListTileThemeData|ListTileTheme)(\.\w+)?(<[\w?<>, ]*>)?\(',
);

const _zero =
    r'(EdgeInsets|EdgeInsetsDirectional)\s*\.\s*(zero\b|'
    r'(all|symmetric|only|fromLTRB|fromSTEB)\(\s*'
    r'((\w+\s*:\s*)?0(\.0)?\s*,?\s*)*\))';

final _zeroPadding = RegExp(
  r'\b(contentPadding|tilePadding)\s*:\s*(const\s+)?' + _zero,
);

/// The offending tiles of [source] as `line: constructor`.
List<String> zeroPaddedTiles(String source) {
  final found = <String>[];
  for (final match in _tile.allMatches(source)) {
    var depth = 1;
    var end = match.end;
    // Arguments of this constructor only, nested widgets left out.
    final own = StringBuffer();
    while (end < source.length && depth > 0) {
      final char = source[end];
      if (char == '(') depth++;
      if (char == ')') depth--;
      if (depth == 1 || _isInsetsCall(own.toString())) own.write(char);
      end++;
    }
    if (_zeroPadding.hasMatch(own.toString())) {
      final line = '\n'.allMatches(source.substring(0, match.start)).length + 1;
      found.add('$line: ${match[1]}');
    }
  }
  return found;
}

/// Whether the text read so far ends inside `padding: EdgeInsets.all(...`.
bool _isInsetsCall(String text) => RegExp(
  r'(contentPadding|tilePadding)\s*:\s*(const\s+)?EdgeInsets\w*\.\w+(\([^()]*)?$',
).hasMatch(text);

void main() {
  test('the check sees zero padding in its spellings', () {
    for (final bad in [
      'ListTile(contentPadding: EdgeInsets.zero)',
      'SwitchListTile(title: Text("a"), contentPadding: const EdgeInsets.all(0))',
      'CheckboxListTile(\n  contentPadding: EdgeInsets.symmetric(horizontal: 0),\n)',
      'RadioListTile<int>(contentPadding: const EdgeInsetsDirectional.zero)',
      'ExpansionTile(tilePadding: EdgeInsets.zero)',
      'ListTileThemeData(contentPadding: EdgeInsets.zero)',
    ]) {
      expect(zeroPaddedTiles(bad), isNotEmpty, reason: bad);
    }
    for (final fine in [
      'ListTile(contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0))',
      'ListTile(title: Padding(padding: EdgeInsets.zero))',
      'InputDecoration(contentPadding: EdgeInsets.zero)',
    ]) {
      expect(zeroPaddedTiles(fine), isEmpty, reason: fine);
    }
  });

  test('no list tile in lib/ has zero padding', () {
    final offenders = [
      for (final file in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>())
        if (file.path.endsWith('.dart'))
          for (final hit in zeroPaddedTiles(file.readAsStringSync()))
            '${file.path}:$hit',
    ];
    expect(offenders, isEmpty);
  });
}
