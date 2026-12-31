// Key table and numeric key dialog of the graph editor (stage 9.6.4): the
// alternative to the mouse. Both only collect a [GraphKeyEdit]; the panel
// applies it through the same gesture API as drags (one Undo step).
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';
import '../../../domain/models/effects.dart';
import '../common/vexumi_controls.dart';
import 'graph_editor_panel.dart';

/// Changed properties of one key; `null` means unchanged.
@immutable
class GraphKeyEdit {
  const GraphKeyEdit({
    this.offsetUs,
    this.value,
    this.interpolation,
    this.tangentMode,
    this.inTangent,
    this.outTangent,
  });

  final int? offsetUs;
  final double? value;
  final KeyframeInterpolation? interpolation;
  final KeyframeTangentMode? tangentMode;
  final KeyframeTangent? inTangent;
  final KeyframeTangent? outTangent;

  bool get isEmpty =>
      offsetUs == null &&
      value == null &&
      interpolation == null &&
      tangentMode == null &&
      inTangent == null &&
      outTangent == null;
}

/// Parses a number typed with either decimal separator.
double? parseGraphNumber(String text) {
  final v = double.tryParse(text.trim().replaceAll(',', '.'));
  return v != null && v.isFinite ? v : null;
}

double _displayFactor(TransformParam p) => switch (p) {
      TransformParam.scale ||
      TransformParam.scaleX ||
      TransformParam.scaleY ||
      TransformParam.opacity =>
        100.0,
      _ => 1.0,
    };

String _number(double v, int decimals, bool isRu) {
  final text = v.toStringAsFixed(decimals);
  return isRu ? text.replaceAll('.', ',') : text;
}

String _timeText(int offsetUs, bool isRu) =>
    _number(offsetUs / 1000000.0, 3, isRu);

String _valueText(TransformParam p, double v, bool isRu) =>
    _number(v * _displayFactor(p), 3, isRu);

/// Table of the keys of one parameter.
class GraphKeyTable extends StatelessWidget {
  const GraphKeyTable({
    super.key,
    required this.strings,
    required this.param,
    required this.keys,
    required this.selected,
    required this.editable,
    required this.onSelect,
    required this.onEdit,
    required this.onDialog,
    required this.onInsertAfter,
    required this.onDelete,
    required this.onInvalid,
  });

  final GraphEditorStrings strings;
  final TransformParam param;
  final List<KeyframePoint> keys;
  final Set<String> selected;
  final bool editable;
  final ValueChanged<String> onSelect;
  final void Function(String id, GraphKeyEdit edit) onEdit;
  final ValueChanged<String> onDialog;
  final ValueChanged<String> onInsertAfter;
  final ValueChanged<String> onDelete;
  final VoidCallback onInvalid;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    if (keys.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            strings.noKeysTable,
            key: const ValueKey('graph_table_empty'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
        ),
      );
    }
    return ColoredBox(
      color: c.surface,
      child: ListView.builder(
        key: const ValueKey('graph_table'),
        primary: false,
        itemCount: keys.length,
        itemBuilder: (ctx, i) => _KeyRow(
          key: ValueKey('graph_row_${keys[i].id}'),
          table: this,
          index: i,
        ),
      ),
    );
  }
}

class _KeyRow extends StatefulWidget {
  const _KeyRow({super.key, required this.table, required this.index});

  final GraphKeyTable table;
  final int index;

  KeyframePoint get point => table.keys[index];

  @override
  State<_KeyRow> createState() => _KeyRowState();
}

class _KeyRowState extends State<_KeyRow> {
  late final TextEditingController _time;
  late final TextEditingController _value;
  final FocusNode _timeFocus = FocusNode(debugLabel: 'GraphKeyTime');
  final FocusNode _valueFocus = FocusNode(debugLabel: 'GraphKeyValue');

  GraphKeyTable get _t => widget.table;

  String get _timeShown =>
      _timeText(widget.point.offsetUs, _t.strings.isRu);
  String get _valueShown =>
      _valueText(_t.param, widget.point.value, _t.strings.isRu);

  @override
  void initState() {
    super.initState();
    _time = TextEditingController(text: _timeShown);
    _value = TextEditingController(text: _valueShown);
    _timeFocus.addListener(() => _onFocus(_timeFocus, _commitTime));
    _valueFocus.addListener(() => _onFocus(_valueFocus, _commitValue));
  }

  @override
  void didUpdateWidget(_KeyRow old) {
    super.didUpdateWidget(old);
    final was = old.table.keys.length > old.index ? old.point : null;
    final changed = was == null ||
        old.table.param != _t.param ||
        old.table.strings.isRu != _t.strings.isRu;
    if (changed || was.offsetUs != widget.point.offsetUs) {
      _time.text = _timeShown;
    }
    if (changed || was.value != widget.point.value) {
      _value.text = _valueShown;
    }
  }

  @override
  void dispose() {
    _time.dispose();
    _value.dispose();
    _timeFocus.dispose();
    _valueFocus.dispose();
    super.dispose();
  }

  void _onFocus(FocusNode node, VoidCallback commit) {
    if (!mounted) return;
    if (node.hasFocus) {
      if (!_t.selected.contains(widget.point.id)) _t.onSelect(widget.point.id);
    } else {
      commit();
    }
  }

  /// Applies the typed time; restores the field when nothing changed.
  void _commitTime() {
    if (!_t.editable || _time.text == _timeShown) return;
    final v = parseGraphNumber(_time.text);
    _time.text = _timeShown;
    if (v == null) {
      _t.onInvalid();
      return;
    }
    _t.onEdit(
        widget.point.id, GraphKeyEdit(offsetUs: (v * 1000000).round()));
  }

  void _commitValue() {
    if (!_t.editable || _value.text == _valueShown) return;
    final v = parseGraphNumber(_value.text);
    _value.text = _valueShown;
    if (v == null) {
      _t.onInvalid();
      return;
    }
    _t.onEdit(widget.point.id,
        GraphKeyEdit(value: v / _displayFactor(_t.param)));
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final s = _t.strings;
    final k = widget.point;
    final number = s.keyOf(widget.index + 1, _t.keys.length);
    final selected = _t.selected.contains(k.id);
    final style = TextStyle(fontSize: 11.5, color: c.textPrimary);

    Widget field(String name, String label, TextEditingController ctrl,
            FocusNode focus, VoidCallback commit) =>
        SizedBox(
          width: 110,
          child: Semantics(
            label: number,
            child: TextField(
              key: ValueKey('graph_row_${name}_${k.id}'),
              controller: ctrl,
              focusNode: focus,
              readOnly: !_t.editable,
              style: style,
              decoration: InputDecoration(
                isDense: true,
                labelText: label,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              ),
              // The default would drop focus out of the editor, and with it
              // every shortcut.
              onEditingComplete: () {},
              onSubmitted: (_) => commit(),
            ),
          ),
        );

    Widget choice<T>(String name, String label, T? value, List<T> items,
            String Function(T) text, ValueChanged<T> onChanged) =>
        SizedBox(
          width: 140,
          child: MergeSemantics(
            child: Semantics(
              label: '$label, $number',
              child: VexumiDropdown<T>(
                dropdownKey: ValueKey('graph_row_${name}_${k.id}'),
                value: value,
                height: 30,
                isDense: true,
                isExpanded: true,
                borderRadius: VexumiSpacing.radiusSm,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                style: style,
                hint: Text(s.noMode, style: style),
                items: [
                  for (final item in items)
                    DropdownMenuItem(value: item, child: Text(text(item))),
                ],
                onChanged: _t.editable
                    ? (v) {
                        if (v != null && v != value) onChanged(v);
                      }
                    : null,
              ),
            ),
          ),
        );

    Widget action(String name, IconData icon, String label,
            VoidCallback? onTap) =>
        IconButton(
          key: ValueKey('graph_row_${name}_${k.id}'),
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          iconSize: 16,
          tooltip: '$label, $number',
          onPressed: onTap,
          icon: Icon(icon),
        );

    return Semantics(
      container: true,
      explicitChildNodes: true,
      selected: selected,
      label: s.keyLabel(_t.param, widget.index + 1, _t.keys.length,
          isAuxiliaryKeyframe(k)),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? c.primaryMuted : Colors.transparent,
          border: Border(
            left: BorderSide(
                color: selected ? c.primary : Colors.transparent, width: 3),
            bottom: BorderSide(color: c.borderSubtle),
          ),
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 26,
              child: ExcludeSemantics(
                child: Text('${widget.index + 1}',
                    style:
                        TextStyle(fontSize: 11.5, color: c.textSecondary)),
              ),
            ),
            field('time', s.timeField, _time, _timeFocus, _commitTime),
            field('value', s.valueField(_t.param), _value, _valueFocus,
                _commitValue),
            choice<KeyframeInterpolation>(
              'interp',
              s.interpolation,
              k.interpolation,
              KeyframeInterpolation.values,
              s.interp,
              (v) => _t.onEdit(k.id, GraphKeyEdit(interpolation: v)),
            ),
            choice<KeyframeTangentMode>(
              'mode',
              s.tangents,
              k.tangentMode,
              KeyframeTangentMode.values,
              s.tangentMode,
              (v) => _t.onEdit(k.id, GraphKeyEdit(tangentMode: v)),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                action('edit', FluentIcons.edit_20_regular, s.edit,
                    _t.editable ? () => _t.onDialog(k.id) : null),
                action('insert', FluentIcons.add_20_regular, s.insertAfter,
                    _t.editable ? () => _t.onInsertAfter(k.id) : null),
                action('delete', FluentIcons.delete_20_regular, s.deleteKey,
                    _t.editable ? () => _t.onDelete(k.id) : null),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Numeric editor of one key (Enter on the graph). Pops a [GraphKeyEdit]
/// with the changed properties, or `null` when cancelled.
class GraphKeyDialog extends StatefulWidget {
  const GraphKeyDialog({
    super.key,
    required this.strings,
    required this.param,
    required this.title,
    required this.point,
    this.inHandle,
    this.outHandle,
  });

  final GraphEditorStrings strings;
  final TransformParam param;
  final String title;
  final KeyframePoint point;

  /// Effective handles; `null` when that side is not a bezier segment.
  final KeyframeTangent? inHandle;
  final KeyframeTangent? outHandle;

  @override
  State<GraphKeyDialog> createState() => _GraphKeyDialogState();
}

class _GraphKeyDialogState extends State<GraphKeyDialog> {
  final Map<String, TextEditingController> _fields = {};
  final Map<String, String> _initial = {};
  late KeyframeInterpolation _interp = widget.point.interpolation;
  late KeyframeTangentMode? _mode = widget.point.tangentMode;
  Set<String> _invalid = const {};

  @override
  void initState() {
    super.initState();
    final s = widget.strings;
    final k = widget.point;
    void add(String name, String text) {
      _initial[name] = text;
      _fields[name] = TextEditingController(text: text);
    }

    add('time', _timeText(k.offsetUs, s.isRu));
    add('value', _valueText(widget.param, k.value, s.isRu));
    for (final (side, h) in [
      ('out', widget.outHandle),
      ('in', widget.inHandle),
    ]) {
      if (h == null) continue;
      add('${side}_x', _number(h.x * 100, 1, s.isRu));
      add('${side}_y', _valueText(widget.param, h.y, s.isRu));
    }
  }

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final invalid = <String>{};
    final values = <String, double>{};
    for (final e in _fields.entries) {
      final v = parseGraphNumber(e.value.text);
      if (v == null) {
        invalid.add(e.key);
      } else {
        values[e.key] = v;
      }
    }
    if (invalid.isNotEmpty) {
      setState(() => _invalid = invalid);
      return;
    }
    bool changed(String name) =>
        _fields[name] != null && _fields[name]!.text != _initial[name];
    final factor = _displayFactor(widget.param);
    KeyframeTangent? handle(String side, KeyframeTangent? was) {
      if (was == null || !(changed('${side}_x') || changed('${side}_y'))) {
        return null;
      }
      return KeyframeTangent(
        changed('${side}_x')
            ? (values['${side}_x']! / 100).clamp(0.0, 1.0)
            : was.x,
        changed('${side}_y') ? values['${side}_y']! / factor : was.y,
      );
    }

    final bezierOut = _interp == KeyframeInterpolation.bezier;
    Navigator.of(context).pop(GraphKeyEdit(
      offsetUs:
          changed('time') ? (values['time']! * 1000000).round() : null,
      value: changed('value') ? values['value']! / factor : null,
      interpolation: _interp == widget.point.interpolation ? null : _interp,
      tangentMode: _mode == widget.point.tangentMode ? null : _mode,
      inTangent: handle('in', widget.inHandle),
      outTangent: bezierOut ? handle('out', widget.outHandle) : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;

    Widget field(String name, String label, {bool autofocus = false}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: TextField(
            key: ValueKey('graph_edit_$name'),
            controller: _fields[name],
            autofocus: autofocus,
            decoration: InputDecoration(
              labelText: label,
              errorText: _invalid.contains(name) ? s.invalidNumber : null,
            ),
            onSubmitted: (_) => _submit(),
          ),
        );

    return AlertDialog(
      title: Text(widget.title, style: const TextStyle(fontSize: 15)),
      content: SizedBox(
        width: 320,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              field('time', s.timeField, autofocus: true),
              field('value', s.valueField(widget.param)),
              DropdownButtonFormField<KeyframeInterpolation>(
                key: const ValueKey('graph_edit_interp'),
                initialValue: _interp,
                decoration: InputDecoration(labelText: s.interpolation),
                items: [
                  for (final i in KeyframeInterpolation.values)
                    DropdownMenuItem(value: i, child: Text(s.interp(i))),
                ],
                onChanged: (v) => setState(() => _interp = v ?? _interp),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<KeyframeTangentMode>(
                key: const ValueKey('graph_edit_mode'),
                initialValue: _mode,
                decoration: InputDecoration(labelText: s.tangents),
                items: [
                  for (final m in KeyframeTangentMode.values)
                    DropdownMenuItem(value: m, child: Text(s.tangentMode(m))),
                ],
                onChanged: (v) => setState(() => _mode = v ?? _mode),
              ),
              const SizedBox(height: 8),
              if (_fields.containsKey('out_x')) ...[
                field('out_x', s.handleTimeField(true)),
                field('out_y', s.handleValueField(true)),
              ],
              if (_fields.containsKey('in_x')) ...[
                field('in_x', s.handleTimeField(false)),
                field('in_y', s.handleValueField(false)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('graph_edit_cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey('graph_edit_ok'),
          onPressed: _submit,
          child: Text(s.apply),
        ),
      ],
    );
  }
}
