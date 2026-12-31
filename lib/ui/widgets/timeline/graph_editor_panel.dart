// Graph editor (stage 9.6.3): the «Graphs» mode of the timeline panel.
//
// Shows the keyframe curve of one transform parameter of the selected clip
// on the timeline's own horizontal scale, scroll position and playhead.
// Every edit goes through ProjectNotifier: drags use the keyframe gesture
// API (one gesture = one Undo step, Esc rolls back, engine sync at most once
// per frame); toolbar/menu actions on several keys are one Undo step too.
//
// Geometry and hit testing live in [GraphEditorLayout]. Accessibility
// (stage 9.6.4): one Semantics node per key and per drawn handle over the
// canvas, full keyboard control, the key table (graph_key_table.dart) and a
// live region announcing results.
import 'dart:async';
import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../domain/models/clip.dart';
import '../../../domain/models/effects.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/vexumi_menu_item.dart';
import 'graph_key_table.dart';

/// The six animatable transform tracks, in display order.
const List<TransformParam> kGraphParams = [
  TransformParam.posX,
  TransformParam.posY,
  TransformParam.scaleX,
  TransformParam.scaleY,
  TransformParam.rotationDeg,
  TransformParam.opacity,
];

/// Scroll position of [c]. While the mode switches, the old lanes scroll
/// view is detached only after layout, so two positions can be attached for
/// one frame; the newest one is ours.
double _scrollPixels(ScrollController c) =>
    c.hasClients ? c.positions.last.pixels : 0.0;

double _maxScroll(ScrollController c) =>
    c.hasClients ? c.positions.last.maxScrollExtent : 0.0;

final RegExp _auxIdPattern = RegExp(r'_aux\d+$');

/// Keys inserted automatically by curve-preserving trim/split/insert
/// (`KeyframeTrack._withCurvePreservingCuts`) carry an `_aux<offset>` suffix.
bool isAuxiliaryKeyframe(KeyframePoint k) => _auxIdPattern.hasMatch(k.id);

/// RU/EN texts of the graph editor.
class GraphEditorStrings {
  const GraphEditorStrings(this.isRu);
  final bool isRu;

  String get modeEdit => isRu ? 'Монтаж' : 'Edit';
  String get modeGraph => isRu ? 'Графики' : 'Graphs';
  String get modeEditTip =>
      isRu ? 'Режим монтажа: дорожки и клипы' : 'Edit mode: tracks and clips';
  String get modeGraphTip => isRu
      ? 'Режим графиков: кривые анимации выбранного клипа'
      : 'Graphs mode: animation curves of the selected clip';
  String get parameters => isRu ? 'Параметры' : 'Parameters';
  String get noClip => isRu
      ? 'Выберите клип на таймлайне, чтобы редактировать его кривые анимации.'
      : 'Select a clip on the timeline to edit its animation curves.';
  String get audioClip => isRu
      ? 'У аудиоклипа нет параметров трансформа.'
      : 'Audio clips have no transform parameters.';
  String get noKeys => isRu
      ? 'Нет ключей. Двойной щелчок — добавить ключ на кривой, Ctrl+щелчок — в точке курсора.'
      : 'No keyframes. Double-click adds a key on the curve, Ctrl+click at the cursor.';
  String get locked => isRu
      ? 'Дорожка заблокирована — только просмотр.'
      : 'Track is locked — view only.';
  String get disabled => isRu
      ? 'Анимация параметра выключена: кривая показана, но не применяется.'
      : 'Parameter animation is off: the curve is shown but not applied.';
  String get hint => isRu
      ? 'Перетаскивание — ключи и ручки (Shift — по одной оси, Alt — разорвать ручки, Esc — отмена). Колесо — значения, Ctrl+колесо — время, Alt+колесо — масштаб значений, F — показать всё.'
      : 'Drag keys and handles (Shift: one axis, Alt: break handles, Esc: cancel). Wheel: values, Ctrl+wheel: time, Alt+wheel: value zoom, F: fit.';
  String get auxLegend => isRu ? 'вспомогательный' : 'auxiliary';
  String get auxExplanation => isRu
      ? 'Вспомогательный ключ: добавлен автоматически при обрезке, разрезе или вставке, чтобы форма кривой сохранилась точно (одним сегментом её не выразить). Его можно двигать и удалять как обычный ключ.'
      : 'Auxiliary key: added automatically by a trim, split or insert so the curve keeps its exact shape (one segment cannot express it). Move or delete it like any key.';
  String get addKey => isRu ? 'Добавить ключ' : 'Add keyframe';
  String get addKeyAtPlayhead =>
      isRu ? 'Добавить ключ на плейхеде' : 'Add keyframe at playhead';
  String get deleteKeys => isRu ? 'Удалить ключи' : 'Delete keyframes';
  String get fit => isRu ? 'Показать всё (F)' : 'Fit view (F)';
  String get interpolation => isRu ? 'Интерполяция' : 'Interpolation';
  String get tangents => isRu ? 'Касательные' : 'Tangents';
  String keyOf(int index, int count) =>
      isRu ? 'ключ $index из $count' : 'key $index of $count';
  String selectedCount(int n) => isRu ? 'выбрано: $n' : '$n selected';

  // ----------------------------------- stage 9.6.4: keyboard and semantics

  String get viewGraph => isRu ? 'График' : 'Graph';
  String get viewTable => isRu ? 'Таблица' : 'Table';
  String get keyboard => isRu ? 'Клавиатура' : 'Keyboard';
  String get keyboardHelp => isRu
      ? 'Стрелки влево и вправо — выбор ключа (Shift — добавить), Home и End — первый и последний.\n'
          'Alt+влево и вправо — сдвиг на кадр, вверх и вниз — значение (с Shift ×10).\n'
          'PageUp и PageDown — параметр. H — ручки ключа, затем стрелки меняют ручку (Alt — разорвать).\n'
          '1–6 — тип интерполяции, T — режим касательных. Enter — изменить числами.\n'
          'Insert или K — ключ на плейхеде, Shift+Insert — между ключами. Delete — удалить.\n'
          'Shift+F10 — меню, F — показать всё, плюс и минус — масштаб значений, Esc — назад.\n'
          'Ctrl+A — все ключи, Ctrl+влево и вправо — плейхед, Ctrl+Z и Ctrl+Y — отмена и повтор.'
      : 'Left and Right: select a key (Shift: extend), Home and End: first and last.\n'
          'Alt+Left and Right: move by a frame, Up and Down: value (Shift ×10).\n'
          'PageUp and PageDown: parameter. H: key handles, then arrows edit the handle (Alt: break).\n'
          '1–6: interpolation, T: tangent mode. Enter: edit numerically.\n'
          'Insert or K: key at playhead, Shift+Insert: between keys. Delete: remove.\n'
          'Shift+F10: menu, F: fit, plus and minus: value zoom, Esc: back.\n'
          'Ctrl+A: all keys, Ctrl+Left and Right: playhead, Ctrl+Z and Ctrl+Y: undo and redo.';
  String get close => isRu ? 'Закрыть' : 'Close';
  String canvasLabel(TransformParam p, int count) => isRu
      ? 'График кривой: ${param(p)}, ключей: $count'
      : 'Curve graph: ${param(p)}, keyframes: $count';
  String keyLabel(TransformParam p, int index, int count, bool auxiliary) =>
      '${param(p)}, ${keyOf(index, count)}'
      '${auxiliary ? ', $auxLegend' : ''}';
  String keyValue(TransformParam p, KeyframePoint k) => [
        '${seconds(k.offsetUs)}; ${value(p, k.value)}; '
            '${interp(k.interpolation)}',
        if (k.tangentMode != null) tangentMode(k.tangentMode!),
      ].join(', ');
  String handleLabel(TransformParam p, int index, int count, bool out) {
    final side = out
        ? (isRu ? 'исходящая ручка' : 'out handle')
        : (isRu ? 'входящая ручка' : 'in handle');
    return '${param(p)}, ${keyOf(index, count)}, $side';
  }

  /// Handle as its time share of the segment and the value it pulls to.
  String handleValue(TransformParam p, double keyValue, KeyframeTangent h) {
    final time = (h.x * 100).round();
    final to = value(p, keyValue + h.y);
    return isRu
        ? 'длина $time % сегмента; значение $to'
        : 'length $time % of segment; value $to';
  }

  String get edit => isRu ? 'Изменить…' : 'Edit…';
  String get deleteKey => isRu ? 'Удалить ключ' : 'Delete keyframe';
  String get chooseInterpolation =>
      isRu ? 'Тип интерполяции…' : 'Interpolation type…';
  String get moveEarlier =>
      isRu ? 'Сдвинуть на кадр раньше' : 'Move one frame earlier';
  String get moveLater =>
      isRu ? 'Сдвинуть на кадр позже' : 'Move one frame later';
  String get handleShorter => isRu ? 'Укоротить ручку' : 'Shorten handle';
  String get handleLonger => isRu ? 'Удлинить ручку' : 'Lengthen handle';
  String get insertAfter =>
      isRu ? 'Вставить ключ после' : 'Insert keyframe after';
  String get timeField => isRu ? 'Время, с' : 'Time, s';
  String valueField(TransformParam p) {
    final unit = switch (p) {
      TransformParam.scale ||
      TransformParam.scaleX ||
      TransformParam.scaleY ||
      TransformParam.opacity =>
        ', %',
      TransformParam.rotationDeg => ', °',
      _ => '',
    };
    return isRu ? 'Значение$unit' : 'Value$unit';
  }

  String handleTimeField(bool out) => out
      ? (isRu ? 'Исходящая ручка: длина, %' : 'Out handle: length, %')
      : (isRu ? 'Входящая ручка: длина, %' : 'In handle: length, %');
  String handleValueField(bool out) => out
      ? (isRu ? 'Исходящая ручка: смещение значения' : 'Out handle: value offset')
      : (isRu ? 'Входящая ручка: смещение значения' : 'In handle: value offset');
  String get noMode => isRu ? 'Не задан' : 'Not set';
  String get apply => isRu ? 'Применить' : 'Apply';
  String get cancel => isRu ? 'Отмена' : 'Cancel';
  String get invalidNumber => isRu ? 'Введите число' : 'Enter a number';
  String get noKeysTable => isRu
      ? 'Нет ключей. Добавьте ключ: Insert или кнопка «+».'
      : 'No keyframes. Add one with Insert or the “+” button.';

  // Live region announcements.
  String added(String key) => isRu ? 'Добавлен. $key' : 'Added. $key';
  String deleted(int n) =>
      isRu ? 'Удалено ключей: $n' : 'Keyframes deleted: $n';
  String changed(String key) => isRu ? 'Изменено. $key' : 'Changed. $key';
  String changedCount(int n) =>
      isRu ? 'Изменено ключей: $n' : 'Keyframes changed: $n';
  String get unchanged => isRu
      ? 'Без изменений: достигнут предел или значение уже задано.'
      : 'Unchanged: limit reached or value already set.';
  String get noSelection => isRu
      ? 'Ключ не выбран. Стрелки влево и вправо выбирают ключ.'
      : 'No keyframe selected. Left and Right select one.';
  String get noHandles => isRu
      ? 'У ключа нет ручек: задайте тип «Безье» (клавиша 6).'
      : 'This key has no handles: set the Bezier type (key 6).';
  String get undone => isRu ? 'Отменено' : 'Undone';
  String get redone => isRu ? 'Повторено' : 'Redone';
  String get nothingToUndo => isRu ? 'Нечего отменять' : 'Nothing to undo';
  String get nothingToRedo => isRu ? 'Нечего повторять' : 'Nothing to redo';
  String parameterShown(TransformParam p, int count) => isRu
      ? 'Параметр: ${param(p)}, ключей: $count'
      : 'Parameter: ${param(p)}, keyframes: $count';

  String param(TransformParam p) => switch (p) {
        TransformParam.posX => isRu ? 'Позиция X' : 'Position X',
        TransformParam.posY => isRu ? 'Позиция Y' : 'Position Y',
        TransformParam.scale => isRu ? 'Масштаб' : 'Scale',
        TransformParam.scaleX => isRu ? 'Масштаб X' : 'Scale X',
        TransformParam.scaleY => isRu ? 'Масштаб Y' : 'Scale Y',
        TransformParam.rotationDeg => isRu ? 'Поворот' : 'Rotation',
        TransformParam.opacity => isRu ? 'Непрозрачность' : 'Opacity',
      };

  String interp(KeyframeInterpolation i) => switch (i) {
        KeyframeInterpolation.hold => isRu ? 'Удержание' : 'Hold',
        KeyframeInterpolation.linear => isRu ? 'Линейная' : 'Linear',
        KeyframeInterpolation.easeIn => isRu ? 'Плавный вход' : 'Ease In',
        KeyframeInterpolation.easeOut => isRu ? 'Плавный выход' : 'Ease Out',
        KeyframeInterpolation.easeInOut => isRu ? 'Плавно' : 'Ease In/Out',
        KeyframeInterpolation.bezier => isRu ? 'Безье' : 'Bezier',
      };

  String tangentMode(KeyframeTangentMode m) => switch (m) {
        KeyframeTangentMode.auto => isRu ? 'Авто' : 'Auto',
        KeyframeTangentMode.aligned => isRu ? 'Выровненные' : 'Aligned',
        KeyframeTangentMode.free => isRu ? 'Свободные' : 'Free',
      };

  String seconds(int us) {
    final s = us / 1000000.0;
    final text = s.toStringAsFixed(2);
    return isRu ? '${text.replaceAll('.', ',')} с' : '$text s';
  }

  /// Value of [p] in display units (fractions, %, °).
  String value(TransformParam p, double v) {
    final String text;
    switch (p) {
      case TransformParam.scale:
      case TransformParam.scaleX:
      case TransformParam.scaleY:
      case TransformParam.opacity:
        text = '${(v * 100).toStringAsFixed(1)} %';
      case TransformParam.rotationDeg:
        text = '${v.toStringAsFixed(1)}°';
      case TransformParam.posX:
      case TransformParam.posY:
        text = v.toStringAsFixed(3);
    }
    return isRu ? text.replaceAll('.', ',') : text;
  }
}

/// «Edit | Graphs» switch of the timeline panel (icons only when [compact]).
class TimelineModeSwitch extends StatelessWidget {
  const TimelineModeSwitch({
    super.key,
    required this.graphMode,
    required this.onChanged,
    required this.isRu,
    this.compact = false,
  });

  final bool graphMode;
  final ValueChanged<bool> onChanged;
  final bool isRu;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final s = GraphEditorStrings(isRu);
    final c = VexumiColors.of(context);
    Widget chip(bool graph, IconData icon, String label, String tip) {
      final active = graph == graphMode;
      return MergeSemantics(
        child: Semantics(
          button: true,
          selected: active,
          label: label,
          child: Tooltip(
            message: tip,
            child: InkWell(
              key: ValueKey(
                  graph ? 'timeline_mode_graph' : 'timeline_mode_edit'),
              borderRadius: BorderRadius.circular(5),
              onTap: active ? null : () => onChanged(graph),
              child: ExcludeSemantics(
                child: Container(
                  padding: EdgeInsets.symmetric(
                      horizontal: compact ? 6 : 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: active ? c.primaryMuted : Colors.transparent,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                        color: active ? c.primary : c.borderSubtle, width: 1),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon,
                          size: 14,
                          color: active ? c.primary : c.textSecondary),
                      if (!compact) ...[
                        const SizedBox(width: 4),
                        Text(
                          label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight:
                                active ? FontWeight.w700 : FontWeight.w500,
                            color: active ? c.primary : c.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          chip(false, FluentIcons.timeline_20_regular, s.modeEdit,
              s.modeEditTip),
          const SizedBox(width: 3),
          chip(true, FluentIcons.data_line_20_regular, s.modeGraph,
              s.modeGraphTip),
        ],
      ),
    );
  }
}

/// WCAG contrast ratio of two opaque colours.
double graphContrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// Curve colour and marker shape (index into [_GraphMarker]) of a parameter;
/// the shape keeps parameters apart without relying on colour. A theme colour
/// below 3:1 on the graph background is moved towards the text colour.
Color graphParamColor(VexumiPalette c, TransformParam p) {
  final base = switch (p) {
    TransformParam.posX => c.primary,
    TransformParam.posY => c.success,
    TransformParam.scale || TransformParam.scaleX => c.warning,
    TransformParam.scaleY => c.secondary,
    TransformParam.rotationDeg => c.danger,
    TransformParam.opacity => c.textPrimary,
  };
  var color = base;
  for (var t = 0.1;
      t <= 1.0 &&
          (graphContrast(color, c.background) < 3 ||
              graphContrast(color, c.surface) < 3);
      t += 0.1) {
    color = Color.lerp(base, c.textPrimary, t)!;
  }
  return color;
}

int _markerOf(TransformParam p) => kGraphParams.indexOf(p).clamp(0, 5);

void _paintMarker(Canvas canvas, Offset o, double r, int shape, Paint fill,
    [Paint? stroke]) {
  final path = Path();
  switch (shape) {
    case 0:
      path.addOval(Rect.fromCircle(center: o, radius: r));
    case 1:
      path.addRect(Rect.fromCircle(center: o, radius: r * 0.85));
    case 2:
      path
        ..moveTo(o.dx, o.dy - r)
        ..lineTo(o.dx + r, o.dy + r * 0.8)
        ..lineTo(o.dx - r, o.dy + r * 0.8)
        ..close();
    case 3:
      path
        ..moveTo(o.dx, o.dy + r)
        ..lineTo(o.dx + r, o.dy - r * 0.8)
        ..lineTo(o.dx - r, o.dy - r * 0.8)
        ..close();
    case 4:
      path
        ..moveTo(o.dx, o.dy - r)
        ..lineTo(o.dx + r, o.dy)
        ..lineTo(o.dx, o.dy + r)
        ..lineTo(o.dx - r, o.dy)
        ..close();
    default:
      for (var i = 0; i < 6; i++) {
        final a = math.pi / 6 + i * math.pi / 3;
        final p = o + Offset(math.cos(a), math.sin(a)) * r;
        i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
      }
      path.close();
  }
  canvas.drawPath(path, fill);
  if (stroke != null) canvas.drawPath(path, stroke);
}

class _MarkerGlyph extends StatelessWidget {
  const _MarkerGlyph({required this.shape, required this.color});
  final int shape;
  final Color color;
  @override
  Widget build(BuildContext context) => CustomPaint(
        size: const Size(12, 12),
        painter: _MarkerGlyphPainter(shape, color),
      );
}

class _MarkerGlyphPainter extends CustomPainter {
  _MarkerGlyphPainter(this.shape, this.color);
  final int shape;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) => _paintMarker(
      canvas, size.center(Offset.zero), 4.5, shape, Paint()..color = color);
  @override
  bool shouldRepaint(_MarkerGlyphPainter old) =>
      old.shape != shape || old.color != color;
}

/// Time/value mapping of the canvas (viewport coordinates). Time is shared
/// with the timeline: `x = timelineUs · pxPerSec / 1e6 − scrollX`.
@immutable
class GraphGeometry {
  const GraphGeometry({
    required this.size,
    required this.scrollX,
    required this.pxPerSec,
    required this.clipStartUs,
    required this.vMin,
    required this.vMax,
  });

  static const double rulerHeight = 22.0;
  static const double bottomPad = 10.0;

  final Size size;
  final double scrollX;
  final double pxPerSec;
  final int clipStartUs;
  final double vMin;
  final double vMax;

  double get plotTop => rulerHeight + 8.0;
  double get plotHeight =>
      math.max(1.0, size.height - plotTop - bottomPad);

  double xOfLocal(num localUs) =>
      (clipStartUs + localUs) / 1000000.0 * pxPerSec - scrollX;
  double localOfX(double x) =>
      (x + scrollX) / pxPerSec * 1000000.0 - clipStartUs;
  double xOfTimeline(int us) => us / 1000000.0 * pxPerSec - scrollX;
  int timelineOfX(double x) => ((x + scrollX) / pxPerSec * 1000000.0).round();
  double yOf(double v) => plotTop + (vMax - v) / (vMax - vMin) * plotHeight;
  double valueOfY(double y) => vMax - (y - plotTop) / plotHeight * (vMax - vMin);

  @override
  bool operator ==(Object other) =>
      other is GraphGeometry &&
      other.size == size &&
      other.scrollX == scrollX &&
      other.pxPerSec == pxPerSec &&
      other.clipStartUs == clipStartUs &&
      other.vMin == vMin &&
      other.vMax == vMax;

  @override
  int get hashCode =>
      Object.hash(size, scrollX, pxPerSec, clipStartUs, vMin, vMax);
}

/// One key on screen, with the handles drawn for it (only bezier sides).
@immutable
class GraphKey {
  const GraphKey({
    required this.key,
    required this.index,
    required this.position,
    required this.isAuxiliary,
    this.inHandle,
    this.outHandle,
  });
  final KeyframePoint key;
  final int index;
  final Offset position;
  final bool isAuxiliary;
  final Offset? inHandle;
  final Offset? outHandle;
}

/// Screen layout of one track: key positions, handle positions, hit tests.
class GraphEditorLayout {
  GraphEditorLayout({
    required this.geometry,
    required this.track,
    required Set<String> selected,
  }) : keys = _build(geometry, track, selected);

  static const double keyHitRadius = 8.0;
  static const double handleHitRadius = 7.0;

  final GraphGeometry geometry;
  final KeyframeTrack track;
  final List<GraphKey> keys;

  /// Handle of key [i] on [outSide] as the evaluator sees it, or `null`
  /// when that side is not a bezier segment.
  static KeyframeTangent? effectiveHandle(
      List<KeyframePoint> ks, int i, bool outSide) {
    final k = ks[i];
    if (outSide) {
      if (i + 1 >= ks.length ||
          k.interpolation != KeyframeInterpolation.bezier) {
        return null;
      }
      return k.outTangent ??
          KeyframeTangent(
              KeyframeCurveMath.oneThird, (ks[i + 1].value - k.value) / 3.0);
    }
    if (i == 0 || ks[i - 1].interpolation != KeyframeInterpolation.bezier) {
      return null;
    }
    return k.inTangent ??
        KeyframeTangent(
            KeyframeCurveMath.oneThird, (ks[i - 1].value - k.value) / 3.0);
  }

  static List<GraphKey> _build(
      GraphGeometry g, KeyframeTrack track, Set<String> selected) {
    final ks = track.keyframes;
    return [
      for (var i = 0; i < ks.length; i++)
        () {
          final k = ks[i];
          Offset? inH;
          Offset? outH;
          if (selected.contains(k.id)) {
            final out = effectiveHandle(ks, i, true);
            if (out != null) {
              final dt = out.x.clamp(0.0, 1.0) *
                  (ks[i + 1].offsetUs - k.offsetUs);
              outH = Offset(g.xOfLocal(k.offsetUs + dt), g.yOf(k.value + out.y));
            }
            final inT = effectiveHandle(ks, i, false);
            if (inT != null) {
              final dt = inT.x.clamp(0.0, 1.0) *
                  (k.offsetUs - ks[i - 1].offsetUs);
              inH = Offset(g.xOfLocal(k.offsetUs - dt), g.yOf(k.value + inT.y));
            }
          }
          return GraphKey(
            key: k,
            index: i,
            position: Offset(g.xOfLocal(k.offsetUs), g.yOf(k.value)),
            isAuxiliary: isAuxiliaryKeyframe(k),
            inHandle: inH,
            outHandle: outH,
          );
        }(),
    ];
  }

  GraphKey? hitKey(Offset p) {
    GraphKey? best;
    var bestD = keyHitRadius;
    for (final k in keys) {
      final d = (k.position - p).distance;
      if (d <= bestD) {
        bestD = d;
        best = k;
      }
    }
    return best;
  }

  /// `(key, outSide)` of the handle under [p].
  (GraphKey, bool)? hitHandle(Offset p) {
    for (final k in keys) {
      if (k.outHandle != null &&
          (k.outHandle! - p).distance <= handleHitRadius) {
        return (k, true);
      }
      if (k.inHandle != null && (k.inHandle! - p).distance <= handleHitRadius) {
        return (k, false);
      }
    }
    return null;
  }

  Iterable<GraphKey> keysIn(Rect r) => keys.where((k) => r.contains(k.position));
}

enum _DragKind { keys, handle, box, scrub }

class _DragState {
  _DragState(this.kind, this.down) : current = down;
  final _DragKind kind;
  final Offset down;
  Offset current;
  bool started = false;
  bool cancelled = false;
  TimelineClip? base;
  String? handleKeyId;
  bool handleOut = true;
  Set<String> boxBase = const {};
}

enum _MenuAction { add, delete, fit }

/// The «Graphs» mode body of the timeline panel.
class GraphEditorPanel extends ConsumerStatefulWidget {
  const GraphEditorPanel({
    super.key,
    required this.horizontalController,
    required this.contentWidth,
    required this.headerWidth,
    required this.rulerHeight,
    required this.modeSwitch,
    this.compact = false,
  });

  /// The timeline's horizontal scroll controller (same scroll position).
  final ScrollController horizontalController;

  /// Width of the timeline content at the current zoom.
  final double contentWidth;
  final double headerWidth;
  final double rulerHeight;
  final Widget modeSwitch;
  final bool compact;

  @override
  ConsumerState<GraphEditorPanel> createState() => GraphEditorPanelState();
}

class GraphEditorPanelState extends ConsumerState<GraphEditorPanel> {
  final FocusNode _focus = FocusNode(debugLabel: 'GraphEditorCanvas');
  late final ProjectNotifier _notifier;

  TransformParam _param = TransformParam.posX;
  Set<String> _selected = <String>{};
  String? _clipId;
  double? _vMin;
  double? _vMax;
  _DragState? _drag;
  String? _hoverKeyId;
  String? _statusOverride;
  Duration? _lastEmptyDownAt;
  Offset? _lastEmptyDownPos;
  GraphEditorLayout? _layout;
  final GlobalKey _canvasBoxKey = GlobalKey();

  /// Keyboard cursor inside the selection.
  String? _activeId;

  /// Focused handle of the active key (`true`: out); `null`: the key itself.
  bool? _handleOut;
  bool _tableMode = false;
  String _announcement = '';

  /// Currently shown parameter.
  TransformParam get parameter => _param;

  /// Selected key ids of the shown track.
  Set<String> get selectedKeyIds => Set.unmodifiable(_selected);

  /// Layout of the last frame.
  GraphEditorLayout? get layout => _layout;

  /// Key the keyboard acts on.
  String? get activeKeyId {
    if (_activeId != null && _selected.contains(_activeId)) return _activeId;
    return _selected.length == 1 ? _selected.first : null;
  }

  bool? get activeHandleOut => _handleOut;
  bool get tableMode => _tableMode;

  /// Last text given to the live region.
  String get announcement => _announcement;

  @override
  void initState() {
    super.initState();
    _notifier = ref.read(projectProvider.notifier);
    widget.horizontalController.addListener(_onScroll);
  }

  @override
  void didUpdateWidget(GraphEditorPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.horizontalController != widget.horizontalController) {
      oldWidget.horizontalController.removeListener(_onScroll);
      widget.horizontalController.addListener(_onScroll);
    }
  }

  @override
  void dispose() {
    widget.horizontalController.removeListener(_onScroll);
    final d = _drag;
    if (d != null && d.started && !d.cancelled) {
      _notifier.cancelKeyframeGesture();
    }
    _focus.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (mounted) setState(() {});
  }

  GraphEditorStrings get _s => GraphEditorStrings(
      ref.read(settingsProvider).language == AppLanguage.ru);

  TimelineClip? get _clip {
    final id = _clipId;
    return id == null ? null : ref.read(projectProvider).project.clipById(id);
  }

  bool _isLocked(TimelineClip clip) =>
      ref
          .read(projectProvider)
          .project
          .tracks
          .where((t) => t.id == clip.trackId)
          .firstOrNull
          ?.locked ??
      false;

  /// Track shown for [clip] (scale shows the X track, like the inspector).
  KeyframeTrack _trackOf(TimelineClip clip) =>
      clip.transform.trackFor(_param);

  void selectParameter(TransformParam p) {
    if (p == _param) return;
    setState(() {
      _param = p;
      _selected = {};
      _activeId = null;
      _handleOut = null;
      _vMin = _vMax = null;
    });
    final clip = _clip;
    if (clip != null) {
      _announce(_s.parameterShown(p, _trackOf(clip).keyframes.length));
    }
  }

  void setTableMode(bool value) {
    if (value == _tableMode) return;
    setState(() {
      _tableMode = value;
      _handleOut = null;
      _hoverKeyId = null;
      _layout = null;
    });
  }

  /// Puts [text] into the live region. The Windows embedder of Flutter raises
  /// no live-region events, so there the text is also sent as an announcement
  /// (only when assistive technology is attached). [speak] is off when focus
  /// moves to a node or field that is read out anyway.
  void _announce(String text, {bool speak = true}) {
    if (!mounted) return;
    setState(() => _announcement = text);
    if (speak &&
        text.isNotEmpty &&
        defaultTargetPlatform == TargetPlatform.windows &&
        SemanticsBinding.instance.semanticsEnabled) {
      SemanticsService.sendAnnouncement(
          View.of(context), text, Directionality.of(context));
    }
  }

  /// «Parameter, key i of n: time; value; type» of key [id].
  String? _describe(String? id) {
    final clip = _clip;
    if (clip == null || id == null) return null;
    final s = _s;
    final ks = _trackOf(clip).keyframes;
    final i = ks.indexWhere((k) => k.id == id);
    if (i < 0) return null;
    return '${s.keyLabel(_param, i + 1, ks.length, isAuxiliaryKeyframe(ks[i]))}'
        ': ${s.keyValue(_param, ks[i])}';
  }

  String? _describeHandle(String id, bool out) {
    final clip = _clip;
    if (clip == null) return null;
    final s = _s;
    final ks = _trackOf(clip).keyframes;
    final i = ks.indexWhere((k) => k.id == id);
    if (i < 0) return null;
    final h = GraphEditorLayout.effectiveHandle(ks, i, out);
    if (h == null) return null;
    return '${s.handleLabel(_param, i + 1, ks.length, out)}'
        ': ${s.handleValue(_param, ks[i].value, h)}';
  }

  // ----------------------------------------------------------- selection

  /// Makes [id] the active key; [extend] keeps the rest of the selection.
  void selectKey(String id, {bool extend = false, bool announce = true}) {
    setState(() {
      _selected = extend ? {..._selected, id} : {id};
      _activeId = id;
      _handleOut = null;
      _statusOverride = null;
    });
    _ensureVisible(id);
    if (announce) _announce(_describe(id) ?? '', speak: false);
  }

  /// Home / End.
  void _selectEnd({required bool last}) {
    final clip = _clip;
    if (clip == null) return;
    final ks = _trackOf(clip).keyframes;
    if (ks.isEmpty) {
      _announce(_s.noKeysTable);
      return;
    }
    selectKey(last ? ks.last.id : ks.first.id);
  }

  /// Previous (-1) or next (+1) key; [extend] grows or shrinks the range.
  void _stepKey(int delta, {bool extend = false}) {
    final clip = _clip;
    if (clip == null) return;
    final ks = _trackOf(clip).keyframes;
    if (ks.isEmpty) {
      _announce(_s.noKeysTable);
      return;
    }
    final current = activeKeyId;
    final i = ks.indexWhere((k) => k.id == current);
    final next = i < 0
        ? (delta > 0 ? 0 : ks.length - 1)
        : (i + delta).clamp(0, ks.length - 1);
    final id = ks[next].id;
    if (extend && i >= 0 && id != current && _selected.contains(id)) {
      _selected = Set.of(_selected)..remove(current);
    }
    selectKey(id, extend: extend);
  }

  /// Scrolls the graph so that key [id] is on screen.
  void _ensureVisible(String id) {
    final g = _layout?.geometry;
    final clip = _clip;
    if (g == null || clip == null || _tableMode) return;
    final k = _trackOf(clip).keyframes.where((k) => k.id == id).firstOrNull;
    if (k == null) return;
    final c = widget.horizontalController;
    final x = g.xOfLocal(k.offsetUs);
    if (c.hasClients && (x < 16 || x > g.size.width - 16)) {
      c.jumpTo((_scrollPixels(c) + x - g.size.width / 2)
          .clamp(0.0, _maxScroll(c)));
    }
    final span = g.vMax - g.vMin;
    if (k.value < g.vMin + span * 0.05 || k.value > g.vMax - span * 0.05) {
      setState(() {
        _vMin = k.value - span / 2;
        _vMax = k.value + span / 2;
      });
    }
  }

  // ---------------------------------------------------------------- view

  /// Value range showing the whole curve of [track] over [clip].
  (double, double) _fitRange(TimelineClip clip, KeyframeTrack track) {
    final base = clip.transform.baseValueFor(_param);
    var lo = double.infinity;
    var hi = double.negativeInfinity;
    void add(double v) {
      if (!v.isFinite) return;
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }

    if (track.isEmpty) {
      add(base);
    } else {
      final curve = track.enabled ? track : track.copyWith(enabled: true);
      final ks = track.keyframes;
      for (var i = 0; i < ks.length; i++) {
        add(ks[i].value);
        final out = GraphEditorLayout.effectiveHandle(ks, i, true);
        final inT = GraphEditorLayout.effectiveHandle(ks, i, false);
        if (out != null) add(ks[i].value + out.y);
        if (inT != null) add(ks[i].value + inT.y);
      }
      const n = 400;
      for (var j = 0; j <= n; j++) {
        add(curve.evaluateAt(clip.durationUs * j ~/ n, fallbackValue: base));
      }
    }
    final minSpan = switch (_param) {
      TransformParam.rotationDeg => 20.0,
      _ => 0.2,
    };
    var span = hi - lo;
    if (span < minSpan) {
      final mid = (hi + lo) / 2;
      lo = mid - minSpan / 2;
      hi = mid + minSpan / 2;
      span = minSpan;
    }
    return (lo - span * 0.12, hi + span * 0.12);
  }

  void fitView() {
    final clip = _clip;
    if (clip == null) return;
    final (lo, hi) = _fitRange(clip, _trackOf(clip));
    setState(() {
      _vMin = lo;
      _vMax = hi;
    });
    final c = widget.horizontalController;
    final g = _layout?.geometry;
    if (c.hasClients && g != null) {
      final x0 = g.xOfLocal(0) + g.scrollX;
      final target = (x0 - 40).clamp(0.0, _maxScroll(c));
      c.jumpTo(target);
    }
  }

  /// Scales the value axis around the active key (or its middle).
  void _zoomValues(double factor) {
    final lo = _vMin;
    final hi = _vMax;
    final clip = _clip;
    if (lo == null || hi == null || clip == null) return;
    final anchor = _trackOf(clip)
            .keyframes
            .where((k) => k.id == activeKeyId)
            .firstOrNull
            ?.value ??
        (lo + hi) / 2;
    setState(() {
      _vMin = anchor - (anchor - lo) * factor;
      _vMax = anchor + (hi - anchor) * factor;
    });
  }

  void _selectAll() {
    final clip = _clip;
    if (clip == null) return;
    final ks = _trackOf(clip).keyframes;
    setState(() {
      _selected = {for (final k in ks) k.id};
      _handleOut = null;
    });
    _announce(_s.selectedCount(ks.length));
  }

  // ------------------------------------------------------------- editing

  /// Applies [edit] to the clip as one Undo step (through the gesture API,
  /// so a locked track refuses it). `null`: refused; `false`: nothing changed.
  bool? _applyClipEdit(
      String description, TimelineClip Function(TimelineClip clip) edit) {
    final clip = _clip;
    if (clip == null) return null;
    if (!_notifier.beginKeyframeGesture(clip.id)) {
      setState(() => _statusOverride = _s.locked);
      _announce(_s.locked);
      return null;
    }
    final current = _clip!;
    final next = edit(current);
    // Clips have no value equality: without this an edit at a limit would
    // leave an empty Undo step.
    if (next.transform == current.transform) {
      _notifier.cancelKeyframeGesture();
      return false;
    }
    _notifier.updateKeyframeGesture(next);
    return _notifier.commitKeyframeGesture(description: description);
  }

  /// [_applyClipEdit] for an edit of the shown track.
  bool? _applyBatch(
          String description, KeyframeTrack Function(KeyframeTrack t) edit) =>
      _applyClipEdit(
          description,
          (clip) => clip.copyWith(
              transform:
                  clip.transform.withTrack(_param, edit(_trackOf(clip)))));

  /// Announces the result of an edit of [ids].
  void _announceEdit(bool? changed, Set<String> ids) {
    if (changed == null) return;
    if (!changed) {
      _announce(_s.unchanged);
    } else if (ids.length == 1) {
      _announce(_s.changed(_describe(ids.first) ?? ''));
    } else {
      _announce(_s.changedCount(ids.length));
    }
  }

  void setInterpolation(KeyframeInterpolation interp) {
    final ids = Set.of(_selected);
    if (ids.isEmpty) {
      _announce(_s.noSelection);
      return;
    }
    _announceEdit(
        _applyBatch('Change keyframe interpolation', (t) {
          var next = t;
          for (final id in ids) {
            next = next.withInterpolation(id, interp);
          }
          return next;
        }),
        ids);
  }

  void setTangentMode(KeyframeTangentMode mode) {
    final ids = Set.of(_selected);
    if (ids.isEmpty) {
      _announce(_s.noSelection);
      return;
    }
    _announceEdit(
        _applyBatch('Change tangent mode', (t) {
          var next = t;
          for (final id in ids) {
            next = next.withTangentMode(id, mode);
          }
          return next;
        }),
        ids);
  }

  void _cycleTangentMode() {
    final clip = _clip;
    final id = activeKeyId ?? _selected.firstOrNull;
    if (clip == null || id == null) {
      _announce(_s.noSelection);
      return;
    }
    final mode = _trackOf(clip)
        .keyframes
        .where((k) => k.id == id)
        .firstOrNull
        ?.tangentMode;
    const modes = KeyframeTangentMode.values;
    setTangentMode(
        modes[mode == null ? 0 : (modes.indexOf(mode) + 1) % modes.length]);
  }

  void deleteSelected() {
    final ids = Set.of(_selected);
    if (ids.isEmpty) {
      _announce(_s.noSelection);
      return;
    }
    final changed = _applyBatch('Remove keyframes', (t) {
      var next = t;
      for (final id in ids) {
        next = next.removeById(id);
      }
      return next.recomputeAutoTangents();
    });
    if (changed == null) return;
    setState(() {
      _selected = {};
      _activeId = null;
      _handleOut = null;
    });
    _announce(_s.deleted(ids.length));
  }

  /// Keyboard/table deletion of key [id] alone.
  void _deleteKey(String id) {
    selectKey(id, announce: false);
    deleteSelected();
  }

  /// [base] with the selected keys shifted by [dtUs] and [dv].
  TimelineClip _shifted(TimelineClip base, int dtUs, double dv) {
    final track = base.transform.trackFor(_param);
    // Move the leading key first so neighbours do not block each other.
    final moving = track.keyframes.where((k) => _selected.contains(k.id)).toList()
      ..sort((a, b) => dtUs > 0
          ? b.offsetUs.compareTo(a.offsetUs)
          : a.offsetUs.compareTo(b.offsetUs));
    var clip = base;
    for (final k in moving) {
      clip = _notifier.withKeyframeMoved(clip, _param, k.id,
              offsetUs: dtUs == 0 ? null : k.offsetUs + dtUs,
              value: dv == 0 ? null : k.value + dv) ??
          clip;
    }
    return clip;
  }

  /// Keyboard value step: 1 % / 1° / 0,01.
  double get _valueStep =>
      _param == TransformParam.rotationDeg ? 1.0 : 0.01;

  /// Moves the selected keys by [frames] and/or [steps] of value.
  void nudge({int frames = 0, int steps = 0}) {
    final ids = Set.of(_selected);
    if (ids.isEmpty) {
      _announce(_s.noSelection);
      return;
    }
    final frameUs = ref.read(projectProvider).project.fps.frameDurationUs;
    final changed = _applyClipEdit(
        frames != 0 ? 'Move keyframes' : 'Change keyframe value',
        (clip) => _shifted(clip, frames * frameUs, steps * _valueStep));
    _announceEdit(changed, ids);
    final id = activeKeyId;
    if (id != null) _ensureVisible(id);
  }

  /// Changes a handle of the active key: [dx] in hundredths of its segment
  /// towards screen right, [steps] of value.
  void nudgeHandle(bool out,
      {int dx = 0, int steps = 0, bool breakAlignment = false}) {
    final clip = _clip;
    final id = activeKeyId;
    if (clip == null || id == null) {
      _announce(_s.noSelection);
      return;
    }
    final ks = _trackOf(clip).keyframes;
    final i = ks.indexWhere((k) => k.id == id);
    final h = i < 0 ? null : GraphEditorLayout.effectiveHandle(ks, i, out);
    if (h == null) {
      _announce(_s.noHandles);
      return;
    }
    // The in handle's length grows to the left.
    final next = KeyframeTangent(
      (h.x + (out ? dx : -dx) * 0.01).clamp(0.0, 1.0),
      h.y + steps * _valueStep,
    );
    final changed = _applyClipEdit(
        'Edit keyframe handles',
        (c) =>
            _notifier.withKeyframeHandles(c, _param, id,
                inTangent: out ? null : next,
                outTangent: out ? next : null,
                breakAlignment: breakAlignment) ??
            c);
    if (changed == null) return;
    _announce(changed
        ? _s.changed(_describeHandle(id, out) ?? '')
        : _s.unchanged);
  }

  /// H: key → out handle → in handle → key.
  void _cycleHandle() {
    final clip = _clip;
    final id = activeKeyId;
    if (clip == null || id == null) {
      _announce(_s.noSelection);
      return;
    }
    final ks = _trackOf(clip).keyframes;
    final i = ks.indexWhere((k) => k.id == id);
    if (i < 0) return;
    final has = [
      for (final out in [true, false])
        if (GraphEditorLayout.effectiveHandle(ks, i, out) != null) out,
    ];
    if (has.isEmpty) {
      _announce(_s.noHandles);
      return;
    }
    final at = _handleOut == null ? -1 : has.indexOf(_handleOut!);
    final next = at + 1 < has.length ? has[at + 1] : null;
    setState(() {
      // Handles are drawn for selected keys only.
      _activeId = id;
      _handleOut = next;
    });
    _announce((next == null ? _describe(id) : _describeHandle(id, next)) ?? '',
        speak: false);
  }

  /// Applies the numeric changes of the dialog or the table to key [id].
  void applyKeyEdit(String id, GraphKeyEdit edit) {
    if (edit.isEmpty) return;
    final changed = _applyClipEdit('Edit keyframe', (clip) {
      TimelineClip withTrack(TimelineClip c, KeyframeTrack t) =>
          c.copyWith(transform: c.transform.withTrack(_param, t));
      var next = clip;
      if (edit.interpolation != null) {
        next = withTrack(
            next, _trackOf(next).withInterpolation(id, edit.interpolation!));
      }
      if (edit.tangentMode != null) {
        next = withTrack(
            next, _trackOf(next).withTangentMode(id, edit.tangentMode!));
      }
      if (edit.inTangent != null || edit.outTangent != null) {
        next = _notifier.withKeyframeHandles(next, _param, id,
                inTangent: edit.inTangent, outTangent: edit.outTangent) ??
            next;
      }
      if (edit.offsetUs != null || edit.value != null) {
        next = _notifier.withKeyframeMoved(next, _param, id,
                offsetUs: edit.offsetUs, value: edit.value) ??
            next;
      }
      return next;
    });
    if (changed != null) selectKey(id, announce: false);
    _announceEdit(changed, {id});
  }

  void _invalidInput() {
    setState(() => _statusOverride = _s.invalidNumber);
    _announce(_s.invalidNumber);
  }

  /// Opens the numeric dialog for key [id] (default: the active key).
  Future<void> editKey([String? id]) async {
    final clip = _clip;
    id ??= activeKeyId;
    if (clip == null || id == null) {
      _announce(_s.noSelection);
      return;
    }
    if (_isLocked(clip)) {
      _announce(_s.locked);
      return;
    }
    final ks = _trackOf(clip).keyframes;
    final i = ks.indexWhere((k) => k.id == id);
    if (i < 0) return;
    selectKey(id, announce: false);
    final s = _s;
    final before = FocusManager.instance.primaryFocus;
    final result = await showDialog<GraphKeyEdit>(
      context: context,
      builder: (_) => GraphKeyDialog(
        strings: s,
        param: _param,
        title: s.keyLabel(
            _param, i + 1, ks.length, isAuxiliaryKeyframe(ks[i])),
        point: ks[i],
        inHandle: GraphEditorLayout.effectiveHandle(ks, i, false),
        outHandle: GraphEditorLayout.effectiveHandle(ks, i, true),
      ),
    );
    if (!mounted) return;
    if (before?.context != null) before!.requestFocus();
    if (result != null) applyKeyEdit(id, result);
  }

  /// Inserts a key midway to the neighbour of [after] (default: the active
  /// key); at the playhead when there is no such segment.
  void insertKey({bool betweenKeys = false, String? after}) {
    final clip = _clip;
    if (clip == null) return;
    int? local;
    if (betweenKeys) {
      final ks = _trackOf(clip).keyframes;
      final id = after ?? activeKeyId;
      final i = ks.indexWhere((k) => k.id == id);
      if (i >= 0 && ks.length > 1) {
        final j = i + 1 < ks.length ? i + 1 : i - 1;
        local = (ks[i].offsetUs + ks[j].offsetUs) ~/ 2;
      }
    }
    _addKey(localUs: local);
  }

  /// Ctrl+Z / Ctrl+Y inside the graph editor: the app's own commands, plus
  /// an announcement.
  void _history(bool redo) {
    final state = ref.read(projectProvider);
    if (!(redo ? state.canRedo : state.canUndo)) {
      _announce(redo ? _s.nothingToRedo : _s.nothingToUndo);
      return;
    }
    redo ? _notifier.redo() : _notifier.undo();
    _handleOut = null;
    final done = redo ? _s.redone : _s.undone;
    final key = _describe(activeKeyId);
    _announce(key == null ? done : '$done. $key');
  }

  void _addKey({int? localUs, double? value}) {
    final clip = _clip;
    if (clip == null) return;
    final kf = _notifier.addOrUpdateKeyframe(clip.id, _param,
        offsetUs: localUs, value: value);
    setState(() {
      if (kf == null) {
        _statusOverride = _s.locked;
      } else {
        _selected = {kf.id};
        _activeId = kf.id;
        _handleOut = null;
      }
    });
    _announce(kf == null ? _s.locked : _s.added(_describe(kf.id) ?? ''));
  }

  void _addKeyAt(Offset pos, {required bool atCursorValue}) {
    final g = _layout?.geometry;
    final clip = _clip;
    if (g == null || clip == null) return;
    final local = g.localOfX(pos.dx).round().clamp(0, clip.durationUs);
    _addKey(localUs: local, value: atCursorValue ? g.valueOfY(pos.dy) : null);
  }

  TimelineClip _movedKeys(_DragState d, Offset pos) {
    final g = _layout!.geometry;
    final base = d.base!;
    var dx = pos.dx - d.down.dx;
    var dy = pos.dy - d.down.dy;
    if (HardwareKeyboard.instance.isShiftPressed) {
      if (dx.abs() >= dy.abs()) {
        dy = 0;
      } else {
        dx = 0;
      }
    }
    final dtUs = (dx / g.pxPerSec * 1000000.0).round();
    final dv = g.valueOfY(d.down.dy + dy) - g.valueOfY(d.down.dy);
    return _shifted(base, dtUs, dy == 0 ? 0 : dv);
  }

  TimelineClip _movedHandle(_DragState d, Offset pos) {
    final g = _layout!.geometry;
    final base = d.base!;
    final ks = base.transform.trackFor(_param).keyframes;
    final i = ks.indexWhere((k) => k.id == d.handleKeyId);
    if (i < 0) return base;
    final k = ks[i];
    final t = g.localOfX(pos.dx);
    final y = g.valueOfY(pos.dy) - k.value;
    final alt = HardwareKeyboard.instance.isAltPressed;
    if (d.handleOut && i + 1 < ks.length) {
      final h = (ks[i + 1].offsetUs - k.offsetUs).toDouble();
      return _notifier.withKeyframeHandles(base, _param, k.id,
              outTangent:
                  KeyframeTangent(((t - k.offsetUs) / h).clamp(0.0, 1.0), y),
              breakAlignment: alt) ??
          base;
    }
    if (!d.handleOut && i > 0) {
      final h = (k.offsetUs - ks[i - 1].offsetUs).toDouble();
      return _notifier.withKeyframeHandles(base, _param, k.id,
              inTangent:
                  KeyframeTangent(((k.offsetUs - t) / h).clamp(0.0, 1.0), y),
              breakAlignment: alt) ??
          base;
    }
    return base;
  }

  // ------------------------------------------------------------- pointer

  void _onPointerDown(PointerDownEvent e) {
    // The timeline panel focuses itself on pointer down after us; take the
    // focus back right after it (both requests resolve in one microtask).
    scheduleMicrotask(() {
      if (mounted) _focus.requestFocus();
    });
    final layout = _layout;
    final clip = _clip;
    if (layout == null || clip == null || _drag != null) return;
    _statusOverride = null;
    final pos = e.localPosition;
    if (e.buttons & kSecondaryMouseButton != 0) {
      _showContextMenu(e.position, pos);
      return;
    }
    if (e.buttons & kPrimaryMouseButton == 0) return;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final ctrl = HardwareKeyboard.instance.isControlPressed;

    if (pos.dy < GraphGeometry.rulerHeight) {
      _drag = _DragState(_DragKind.scrub, pos);
      _scrub(pos);
      return;
    }
    final handle = layout.hitHandle(pos);
    if (handle != null) {
      setState(() {
        _activeId = handle.$1.key.id;
        _handleOut = handle.$2;
      });
      _drag = _DragState(_DragKind.handle, pos)
        ..handleKeyId = handle.$1.key.id
        ..handleOut = handle.$2;
      return;
    }
    final hit = layout.hitKey(pos);
    if (hit != null) {
      setState(() {
        if (shift) {
          _selected = Set.of(_selected);
          if (!_selected.remove(hit.key.id)) _selected.add(hit.key.id);
        } else if (!_selected.contains(hit.key.id)) {
          _selected = {hit.key.id};
        }
        _activeId = hit.key.id;
        _handleOut = null;
      });
      if (_selected.contains(hit.key.id)) {
        _drag = _DragState(_DragKind.keys, pos);
      }
      return;
    }
    final last = _lastEmptyDownAt;
    final lastPos = _lastEmptyDownPos;
    if (last != null &&
        lastPos != null &&
        e.timeStamp - last <= kDoubleTapTimeout &&
        (pos - lastPos).distance <= kDoubleTapSlop) {
      _lastEmptyDownAt = null;
      _addKeyAt(pos, atCursorValue: false);
      return;
    }
    if (ctrl) {
      _addKeyAt(pos, atCursorValue: true);
      return;
    }
    _lastEmptyDownAt = e.timeStamp;
    _lastEmptyDownPos = pos;
    _drag = _DragState(_DragKind.box, pos)
      ..boxBase = shift ? Set.of(_selected) : const {};
  }

  void _scrub(Offset pos) {
    final g = _layout?.geometry;
    if (g == null) return;
    final project = ref.read(projectProvider).project;
    final us = project.fps.snapToFrameUs(math.max(0, g.timelineOfX(pos.dx)));
    ref.read(playbackProvider.notifier).seekUs(us);
  }

  void _onPointerMove(PointerMoveEvent e) {
    final d = _drag;
    if (d == null || d.cancelled) return;
    final pos = e.localPosition;
    d.current = pos;
    switch (d.kind) {
      case _DragKind.scrub:
        _scrub(pos);
      case _DragKind.box:
        setState(() {});
      case _DragKind.keys:
      case _DragKind.handle:
        if (!d.started) {
          if ((pos - d.down).distance < kTouchSlop / 6) return;
          final clip = _clip;
          if (clip == null || !_notifier.beginKeyframeGesture(clip.id)) {
            d.cancelled = true;
            setState(() => _statusOverride = _s.locked);
            return;
          }
          d.started = true;
          d.base = _clip;
        }
        _notifier.updateKeyframeGesture(d.kind == _DragKind.keys
            ? _movedKeys(d, pos)
            : _movedHandle(d, pos));
    }
  }

  void _onPointerUp(PointerUpEvent e) {
    final d = _drag;
    _drag = null;
    if (d == null) return;
    switch (d.kind) {
      case _DragKind.scrub:
        ref.read(playbackProvider.notifier).flushPendingSeek();
        break;
      case _DragKind.box:
        final rect = Rect.fromPoints(d.down, d.current);
        setState(() {
          _activeId = null;
          _handleOut = null;
          if ((d.current - d.down).distance < 3) {
            if (d.boxBase.isEmpty) _selected = {};
          } else {
            _selected = {
              ...d.boxBase,
              for (final k in _layout?.keysIn(rect) ?? const <GraphKey>[])
                k.key.id,
            };
          }
        });
      case _DragKind.keys:
      case _DragKind.handle:
        if (d.started && !d.cancelled) {
          _notifier.commitKeyframeGesture(
              description: d.kind == _DragKind.keys
                  ? 'Move keyframes'
                  : 'Edit keyframe handles');
          setState(() {});
        }
    }
  }

  void _onPointerCancel(PointerCancelEvent e) {
    final d = _drag;
    _drag = null;
    if (d != null && d.started && !d.cancelled) {
      _notifier.cancelKeyframeGesture();
    }
    setState(() {});
  }

  void _onHover(PointerHoverEvent e) {
    final id = _layout?.hitKey(e.localPosition)?.key.id;
    if (id != _hoverKeyId) setState(() => _hoverKeyId = id);
  }

  void _onSignal(PointerSignalEvent e) {
    if (e is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(e, (event) {
      final s = event as PointerScrollEvent;
      final g = _layout?.geometry;
      if (g == null) return;
      final kb = HardwareKeyboard.instance;
      final c = widget.horizontalController;
      final pos = s.localPosition;
      if (kb.isControlPressed) {
        final anchorSec = (pos.dx + g.scrollX) / g.pxPerSec;
        final factor = s.scrollDelta.dy < 0 ? 1.15 : 1 / 1.15;
        final next = (g.pxPerSec * factor).clamp(12.0, 600.0);
        ref.read(playbackProvider.notifier).setZoom(next);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!c.hasClients) return;
          c.jumpTo((anchorSec * next - pos.dx)
              .clamp(0.0, _maxScroll(c)));
        });
        return;
      }
      if (kb.isShiftPressed || s.scrollDelta.dx != 0) {
        if (!c.hasClients) return;
        final delta =
            s.scrollDelta.dx != 0 ? s.scrollDelta.dx : s.scrollDelta.dy;
        c.jumpTo((_scrollPixels(c) + delta).clamp(0.0, _maxScroll(c)));
        return;
      }
      final span = g.vMax - g.vMin;
      if (kb.isAltPressed) {
        final anchor = g.valueOfY(pos.dy);
        final f = s.scrollDelta.dy < 0 ? 1 / 1.15 : 1.15;
        setState(() {
          _vMin = anchor - (anchor - g.vMin) * f;
          _vMax = anchor + (g.vMax - anchor) * f;
        });
        return;
      }
      final shift = -s.scrollDelta.dy / g.plotHeight * span;
      setState(() {
        _vMin = g.vMin + shift;
        _vMax = g.vMax + shift;
      });
    });
  }

  bool get _dragRunning {
    final d = _drag;
    return d != null && d.started && !d.cancelled;
  }

  static final List<LogicalKeyboardKey> _interpolationKeys = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
  ];
  static final List<LogicalKeyboardKey> _numpadKeys = [
    LogicalKeyboardKey.numpad1,
    LogicalKeyboardKey.numpad2,
    LogicalKeyboardKey.numpad3,
    LogicalKeyboardKey.numpad4,
    LogicalKeyboardKey.numpad5,
    LogicalKeyboardKey.numpad6,
  ];

  /// Keys of the focused canvas. Delete, Insert and Undo/Redo bubble up to
  /// [_onPanelKey].
  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final repeat = e is KeyRepeatEvent;
    final key = e.logicalKey;
    final kb = HardwareKeyboard.instance;
    final d = _drag;
    if (key == LogicalKeyboardKey.escape) {
      if (_dragRunning) {
        _notifier.cancelKeyframeGesture();
        d!.cancelled = true;
        setState(() {});
        return KeyEventResult.handled;
      }
      if (_handleOut != null) {
        setState(() => _handleOut = null);
        _announce(_describe(activeKeyId) ?? '', speak: false);
        return KeyEventResult.handled;
      }
      if (_selected.isNotEmpty) {
        setState(() => _selected = {});
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // No Undo/Redo or other edits while a drag is in progress.
    if (_dragRunning) return KeyEventResult.handled;
    if (kb.isControlPressed || kb.isMetaPressed) return KeyEventResult.ignored;
    final shift = kb.isShiftPressed;
    final alt = kb.isAltPressed;
    final factor = shift ? 10 : 1;

    final horizontal = key == LogicalKeyboardKey.arrowLeft
        ? -1
        : (key == LogicalKeyboardKey.arrowRight ? 1 : 0);
    final vertical = key == LogicalKeyboardKey.arrowDown
        ? -1
        : (key == LogicalKeyboardKey.arrowUp ? 1 : 0);
    if (horizontal != 0) {
      if (_handleOut != null) {
        nudgeHandle(_handleOut!,
            dx: horizontal * factor, breakAlignment: alt);
      } else if (alt) {
        nudge(frames: horizontal * factor);
      } else {
        _stepKey(horizontal, extend: shift);
      }
      return KeyEventResult.handled;
    }
    if (vertical != 0) {
      if (_handleOut != null) {
        nudgeHandle(_handleOut!,
            steps: vertical * factor, breakAlignment: alt);
      } else {
        nudge(steps: vertical * factor);
      }
      return KeyEventResult.handled;
    }
    if (alt) return KeyEventResult.ignored;

    VoidCallback? action;
    final digit = math.max(
        _interpolationKeys.indexOf(key), _numpadKeys.indexOf(key));
    if (digit >= 0) {
      action = () => setInterpolation(KeyframeInterpolation.values[digit]);
    } else if (key == LogicalKeyboardKey.home) {
      action = () => _selectEnd(last: false);
    } else if (key == LogicalKeyboardKey.end) {
      action = () => _selectEnd(last: true);
    } else if (key == LogicalKeyboardKey.pageUp ||
        key == LogicalKeyboardKey.pageDown) {
      final step = key == LogicalKeyboardKey.pageUp ? -1 : 1;
      action = () => selectParameter(kGraphParams[
          (kGraphParams.indexOf(_param) + step) % kGraphParams.length]);
    } else if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      action = editKey;
    } else if (key == LogicalKeyboardKey.keyH) {
      action = _cycleHandle;
    } else if (key == LogicalKeyboardKey.keyT) {
      action = _cycleTangentMode;
    } else if (key == LogicalKeyboardKey.keyF) {
      action = fitView;
    } else if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add ||
        key == LogicalKeyboardKey.numpadAdd) {
      action = () => _zoomValues(1 / 1.15);
    } else if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.numpadSubtract) {
      action = () => _zoomValues(1.15);
    } else if (key == LogicalKeyboardKey.contextMenu ||
        (key == LogicalKeyboardKey.f10 && shift)) {
      action = _showKeyMenu;
    }
    if (action == null) return KeyEventResult.ignored;
    if (!repeat) action();
    return KeyEventResult.handled;
  }

  /// Keys that work anywhere in the graph editor (canvas, table, toolbar).
  KeyEventResult _onPanelKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final clip = _clip;
    if (clip == null || clip.kind == ClipKind.audio) {
      return KeyEventResult.ignored;
    }
    // Text fields of the table keep their own editing keys.
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null &&
        (focused.widget is EditableText ||
            focused.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return KeyEventResult.ignored;
    }
    if (_dragRunning) return KeyEventResult.handled;
    final key = e.logicalKey;
    final kb = HardwareKeyboard.instance;
    final ctrl = kb.isControlPressed;
    VoidCallback? action;
    if (ctrl && key == LogicalKeyboardKey.keyZ) {
      action = () => _history(kb.isShiftPressed);
    } else if (ctrl && key == LogicalKeyboardKey.keyY) {
      action = () => _history(true);
    } else if (ctrl && key == LogicalKeyboardKey.keyA) {
      action = _selectAll;
    } else if (!ctrl &&
        (key == LogicalKeyboardKey.delete ||
            key == LogicalKeyboardKey.backspace)) {
      // Never fall through to «delete the clip» from inside the graph.
      action = deleteSelected;
    } else if (!ctrl &&
        (key == LogicalKeyboardKey.insert ||
            key == LogicalKeyboardKey.keyK)) {
      action = () => insertKey(betweenKeys: kb.isShiftPressed);
    }
    if (action == null) return KeyEventResult.ignored;
    if (e is! KeyRepeatEvent) action();
    return KeyEventResult.handled;
  }

  /// The canvas context menu at the active key (keyboard, assistive tech).
  void _showKeyMenu() {
    final box = _canvasBoxKey.currentContext?.findRenderObject() as RenderBox?;
    final layout = _layout;
    if (box == null || layout == null) return;
    final id = activeKeyId;
    final at = layout.keys.where((k) => k.key.id == id).firstOrNull?.position;
    final local = at == null
        ? box.size.center(Offset.zero)
        : Offset(at.dx.clamp(0.0, box.size.width),
            at.dy.clamp(0.0, box.size.height));
    _showContextMenu(box.localToGlobal(local), local);
  }

  Future<void> _showContextMenu(Offset global, Offset local) async {
    final layout = _layout;
    if (layout == null) return;
    final hit = layout.hitKey(local);
    if (hit != null && !_selected.contains(hit.key.id)) {
      setState(() => _selected = {hit.key.id});
    }
    final s = _s;
    final hasSel = _selected.isNotEmpty;
    final keys = _clip == null
        ? const <KeyframePoint>[]
        : _trackOf(_clip!).keyframes.where((k) => _selected.contains(k.id));
    final interps = {for (final k in keys) k.interpolation};
    final modes = {for (final k in keys) k.tangentMode};
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final result = await showMenu<Object>(
      context: context,
      position: RelativeRect.fromRect(
          global & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        if (hasSel) ...[
          for (final i in KeyframeInterpolation.values)
            buildVexumiPopupMenuItem<Object>(
              value: i,
              icon: interps.length == 1 && interps.first == i
                  ? FluentIcons.checkmark_20_regular
                  : FluentIcons.data_line_20_regular,
              label: '${s.interpolation}: ${s.interp(i)}',
            ),
          const PopupMenuDivider(),
          for (final m in KeyframeTangentMode.values)
            buildVexumiPopupMenuItem<Object>(
              value: m,
              icon: modes.length == 1 && modes.first == m
                  ? FluentIcons.checkmark_20_regular
                  : FluentIcons.arrow_fit_20_regular,
              label: '${s.tangents}: ${s.tangentMode(m)}',
            ),
          const PopupMenuDivider(),
          buildVexumiPopupMenuItem<Object>(
            value: _MenuAction.delete,
            icon: FluentIcons.delete_20_regular,
            label: s.deleteKeys,
            shortcut: 'Del',
            isDanger: true,
          ),
        ] else
          buildVexumiPopupMenuItem<Object>(
            value: _MenuAction.add,
            icon: FluentIcons.add_20_regular,
            label: s.addKey,
          ),
        buildVexumiPopupMenuItem<Object>(
          value: _MenuAction.fit,
          icon: FluentIcons.zoom_fit_20_regular,
          label: s.fit,
        ),
      ],
    );
    if (!mounted || result == null) return;
    switch (result) {
      case KeyframeInterpolation i:
        setInterpolation(i);
      case KeyframeTangentMode m:
        setTangentMode(m);
      case _MenuAction.delete:
        deleteSelected();
      case _MenuAction.add:
        _addKeyAt(local, atCursorValue: false);
      case _MenuAction.fit:
        fitView();
    }
  }

  // --------------------------------------------------------------- build

  String _status(GraphEditorStrings s, TimelineClip clip, KeyframeTrack track,
      bool locked) {
    if (_statusOverride != null) return _statusOverride!;
    final ks = track.keyframes;
    final focusId = _hoverKeyId ?? (_selected.length == 1 ? _selected.first : null);
    final i = focusId == null ? -1 : ks.indexWhere((k) => k.id == focusId);
    if (i >= 0) {
      final k = ks[i];
      final parts = [
        s.param(_param),
        s.keyOf(i + 1, ks.length),
        s.seconds(k.offsetUs),
        s.value(_param, k.value),
        s.interp(k.interpolation),
        if (k.tangentMode != null) s.tangentMode(k.tangentMode!),
      ];
      final text = parts.join(' · ');
      return isAuxiliaryKeyframe(k) ? '$text — ${s.auxExplanation}' : text;
    }
    if (locked) return s.locked;
    if (ks.isEmpty) return s.noKeys;
    if (!track.enabled) return s.disabled;
    if (_selected.length > 1) return s.selectedCount(_selected.length);
    return s.hint;
  }

  @override
  Widget build(BuildContext context) {
    final project = ref.watch(projectProvider.select((st) => st.project));
    final selectedClipId =
        ref.watch(playbackProvider.select((st) => st.selectedClipId));
    final pxPerSec =
        ref.watch(playbackProvider.select((st) => st.zoomPxPerSec));
    final lang = ref.watch(settingsProvider.select((st) => st.language));
    final s = GraphEditorStrings(lang == AppLanguage.ru);
    final c = VexumiColors.of(context);
    final clip =
        selectedClipId == null ? null : project.clipById(selectedClipId);

    if (clip?.id != _clipId) {
      _clipId = clip?.id;
      _selected = {};
      _vMin = _vMax = null;
      _hoverKeyId = null;
      _statusOverride = null;
      _activeId = null;
      _handleOut = null;
      _announcement = '';
    }
    final track = clip == null ? const KeyframeTrack() : _trackOf(clip);
    if (_selected.any((id) => !track.keyframes.any((k) => k.id == id))) {
      _selected = {
        for (final k in track.keyframes)
          if (_selected.contains(k.id)) k.id,
      };
    }
    if (_handleOut != null) {
      final ks = track.keyframes;
      final i = ks.indexWhere((k) => k.id == activeKeyId);
      if (i < 0 ||
          GraphEditorLayout.effectiveHandle(ks, i, _handleOut!) == null) {
        _handleOut = null;
      }
    }
    final locked = clip != null && _isLocked(clip);
    final hasAux = track.keyframes.any(isAuxiliaryKeyframe);
    final editable = clip != null && clip.kind != ClipKind.audio && !locked;

    final left = SizedBox(
      width: widget.headerWidth,
      child: Column(
        children: [
          Container(
            height: widget.rulerHeight,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              color: c.surfaceElevated,
              border: Border(
                right: BorderSide(color: c.border),
                bottom: BorderSide(color: c.border),
              ),
            ),
            child: widget.modeSwitch,
          ),
          Expanded(
            child: Container(
              decoration:
                  BoxDecoration(border: Border(right: BorderSide(color: c.border))),
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                children: [
                  for (final p in kGraphParams)
                    _ParamRow(
                      key: ValueKey('graph_param_${p.name}'),
                      label: s.param(p),
                      color: graphParamColor(c, p),
                      shape: _markerOf(p),
                      keyCount: clip?.transform.trackFor(p).keyframes.length ?? 0,
                      active: clip?.transform.trackFor(p).isActive ?? false,
                      selected: p == _param,
                      compact: widget.compact,
                      onTap: () => selectParameter(p),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    Widget body;
    if (clip == null || clip.kind == ClipKind.audio) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            clip == null ? s.noClip : s.audioClip,
            key: const ValueKey('graph_empty_state'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
        ),
      );
    } else if (_tableMode) {
      _layout = null;
      body = GraphKeyTable(
        strings: s,
        param: _param,
        keys: track.keyframes,
        selected: _selected,
        editable: editable,
        onSelect: (id) => selectKey(id),
        onEdit: applyKeyEdit,
        onDialog: editKey,
        onInsertAfter: (id) => insertKey(betweenKeys: true, after: id),
        onDelete: _deleteKey,
        onInvalid: _invalidInput,
      );
    } else {
      body = LayoutBuilder(builder: (ctx, cons) {
        final size = Size(cons.maxWidth, cons.maxHeight);
        if (_vMin == null || _vMax == null || !(_vMax! > _vMin!)) {
          final (lo, hi) = _fitRange(clip, track);
          _vMin = lo;
          _vMax = hi;
        }
        final hc = widget.horizontalController;
        final geometry = GraphGeometry(
          size: size,
          scrollX: _scrollPixels(hc),
          pxPerSec: pxPerSec,
          clipStartUs: clip.timelineStartUs,
          vMin: _vMin!,
          vMax: _vMax!,
        );
        final layout = GraphEditorLayout(
            geometry: geometry, track: track, selected: _selected);
        _layout = layout;
        final d = _drag;
        return Focus(
          focusNode: _focus,
          onKeyEvent: _onKey,
          onFocusChange: (_) => setState(() {}),
          // The canvas node below carries the focus semantics itself.
          includeSemantics: false,
          child: MouseRegion(
            cursor: _hoverKeyId != null
                ? (editable ? SystemMouseCursors.move : SystemMouseCursors.basic)
                : SystemMouseCursors.precise,
            onExit: (_) {
              if (_hoverKeyId != null) setState(() => _hoverKeyId = null);
            },
            child: Listener(
              key: const ValueKey('graph_canvas'),
              behavior: HitTestBehavior.opaque,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerCancel,
              onPointerHover: _onHover,
              onPointerSignal: _onSignal,
              child: Semantics(
                key: const ValueKey('graph_canvas_semantics'),
                container: true,
                explicitChildNodes: true,
                focusable: true,
                focused: _focus.hasFocus && activeKeyId == null,
                label: s.canvasLabel(_param, track.keyframes.length),
                hint: s.keyboardHelp,
                onTap: _focus.requestFocus,
                child: Stack(
                key: _canvasBoxKey,
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: CustomPaint(
                      painter: _GraphPainter(
                        layout: layout,
                        param: _param,
                        clipDurationUs: clip.durationUs,
                        baseValue: clip.transform.baseValueFor(_param),
                        frameUs: project.fps.frameDurationUs,
                        palette: c,
                        strings: s,
                        selected: _selected,
                        hoverKeyId: _hoverKeyId,
                        box: d != null &&
                                d.kind == _DragKind.box &&
                                (d.current - d.down).distance >= 3
                            ? Rect.fromPoints(d.down, d.current)
                            : null,
                        focused: _focus.hasFocus,
                        dimmed: !track.enabled || locked,
                        activeKeyId: activeKeyId,
                        handleOut: _handleOut,
                      ),
                    ),
                  ),
                  RepaintBoundary(
                    child: CustomPaint(
                      painter: _PlayheadPainter(
                        playheadUs: ref.read(playbackProvider.notifier).playheadUs,
                        geometry: geometry,
                        color: c.playhead,
                      ),
                    ),
                  ),
                  ..._semanticNodes(s, layout, editable),
                ],
              ),
              ),
            ),
          ),
        );
      });
    }

    final right = Column(
      children: [
        _GraphToolbar(
          strings: s,
          param: _param,
          paramColor: graphParamColor(c, _param),
          keys: track.keyframes.where((k) => _selected.contains(k.id)).toList(),
          enabled: editable,
          hasAux: hasAux,
          canAdd: editable,
          onInterpolation: setInterpolation,
          onTangentMode: setTangentMode,
          onAddAtPlayhead: () => _addKey(),
          onDelete: deleteSelected,
          onFit: fitView,
          tableMode: _tableMode,
          onTableMode: setTableMode,
        ),
        Expanded(child: body),
        // Kept alive under the table so the time scroll position survives.
        Offstage(
          offstage: _tableMode,
          child: SizedBox(
            height: 14,
            child: Scrollbar(
              controller: widget.horizontalController,
              thumbVisibility: true,
              child: SingleChildScrollView(
                key: const ValueKey('graph_hscroll'),
                controller: widget.horizontalController,
                scrollDirection: Axis.horizontal,
                child: LayoutBuilder(builder: (ctx, cons) {
                  return SizedBox(width: widget.contentWidth, height: 14);
                }),
              ),
            ),
          ),
        ),
        Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.surfaceElevated,
            border: Border(top: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              Expanded(
                // Own node: otherwise the text becomes the name of the whole
                // timeline panel.
                child: Semantics(
                  container: true,
                  child: Text(
                    clip == null ? '' : _status(s, clip, track, locked),
                    key: const ValueKey('graph_status'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textSecondary),
                  ),
                ),
              ),
              // Results of actions, read out by screen readers. Changes only
              // on an action, so hovering never re-announces.
              Semantics(
                key: const ValueKey('graph_live_region'),
                container: true,
                liveRegion: true,
                label: _announcement,
                child: const SizedBox(width: 1, height: 1),
              ),
            ],
          ),
        ),
      ],
    );

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onKeyEvent: _onPanelKey,
      // Without the groups Tab alternates between parameter list and rows.
      child: Row(children: [
        FocusTraversalGroup(child: left),
        Expanded(child: FocusTraversalGroup(child: right)),
      ]),
    );
  }

  // ----------------------------------------------------------- semantics

  /// One node per key and per drawn handle over the canvas. Nodes of keys
  /// outside the view are kept at its edge, so every key stays reachable.
  List<Widget> _semanticNodes(
      GraphEditorStrings s, GraphEditorLayout layout, bool editable) {
    final size = layout.geometry.size;
    final ks = layout.track.keyframes;
    final active = activeKeyId;

    Widget node(String id, Offset at, Semantics Function(Widget child) wrap) {
      const d = 16.0;
      return Positioned(
        key: ValueKey(id),
        left: at.dx.clamp(d / 2, math.max(d / 2, size.width - d / 2)) - d / 2,
        top: at.dy.clamp(d / 2, math.max(d / 2, size.height - d / 2)) - d / 2,
        width: d,
        height: d,
        child: wrap(const SizedBox.expand()),
      );
    }

    final nodes = <Widget>[];
    for (final k in layout.keys) {
      final id = k.key.id;
      final number = k.index + 1;

      Widget handle(bool out, Offset at) {
        final h = GraphEditorLayout.effectiveHandle(ks, k.index, out)!;
        String text(int steps) => s.handleValue(
            _param, k.key.value, KeyframeTangent(h.x, h.y + steps * _valueStep));
        void select() => setState(() {
              _activeId = id;
              _handleOut = out;
            });
        void change({int dx = 0, int steps = 0}) {
          select();
          nudgeHandle(out, dx: dx, steps: steps);
        }

        // A longer handle points away from its key.
        final away = out ? 1 : -1;
        return node(
          'graph_sem_${out ? 'out' : 'in'}_$id',
          at,
          (child) => Semantics(
            container: true,
            sortKey: OrdinalSortKey(k.index * 3.0 + (out ? 2 : 0)),
            button: true,
            focusable: true,
            focused:
                _focus.hasFocus && active == id && _handleOut == out,
            label: s.handleLabel(_param, number, ks.length, out),
            value: text(0),
            increasedValue: editable ? text(1) : null,
            decreasedValue: editable ? text(-1) : null,
            onTap: () {
              select();
              _focus.requestFocus();
              _announce(_describeHandle(id, out) ?? '', speak: false);
            },
            onIncrease: editable ? () => change(steps: 1) : null,
            onDecrease: editable ? () => change(steps: -1) : null,
            customSemanticsActions: editable
                ? {
                    CustomSemanticsAction(label: s.handleLonger): () =>
                        change(dx: away * 5),
                    CustomSemanticsAction(label: s.handleShorter): () =>
                        change(dx: -away * 5),
                    CustomSemanticsAction(label: s.edit): () => editKey(id),
                  }
                : null,
            child: child,
          ),
        );
      }

      String valueText(double v) =>
          s.keyValue(_param, k.key.copyWith(value: v));
      void act(VoidCallback action) {
        selectKey(id, announce: false);
        action();
      }

      if (k.inHandle != null) nodes.add(handle(false, k.inHandle!));
      nodes.add(node(
        'graph_sem_key_$id',
        k.position,
        (child) => Semantics(
          container: true,
          sortKey: OrdinalSortKey(k.index * 3.0 + 1),
          button: true,
          selected: _selected.contains(id),
          focusable: true,
          focused: _focus.hasFocus && active == id && _handleOut == null,
          label: s.keyLabel(_param, number, ks.length, k.isAuxiliary),
          value: valueText(k.key.value),
          increasedValue:
              editable ? valueText(k.key.value + _valueStep) : null,
          decreasedValue:
              editable ? valueText(k.key.value - _valueStep) : null,
          onTap: () {
            selectKey(id);
            _focus.requestFocus();
          },
          onIncrease:
              editable ? () => act(() => nudge(steps: 1)) : null,
          onDecrease:
              editable ? () => act(() => nudge(steps: -1)) : null,
          customSemanticsActions: editable
              ? {
                  CustomSemanticsAction(label: s.edit): () => editKey(id),
                  CustomSemanticsAction(label: s.deleteKey): () =>
                      _deleteKey(id),
                  CustomSemanticsAction(label: s.chooseInterpolation): () =>
                      act(_showKeyMenu),
                  CustomSemanticsAction(label: s.moveEarlier): () =>
                      act(() => nudge(frames: -1)),
                  CustomSemanticsAction(label: s.moveLater): () =>
                      act(() => nudge(frames: 1)),
                }
              : null,
          child: child,
        ),
      ));
      if (k.outHandle != null) nodes.add(handle(true, k.outHandle!));
    }
    return nodes;
  }
}

class _ParamRow extends StatelessWidget {
  const _ParamRow({
    super.key,
    required this.label,
    required this.color,
    required this.shape,
    required this.keyCount,
    required this.active,
    required this.selected,
    required this.compact,
    required this.onTap,
  });

  final String label;
  final Color color;
  final int shape;
  final int keyCount;
  final bool active;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return MergeSemantics(
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        value: '$keyCount',
        child: InkWell(
          onTap: onTap,
          child: ExcludeSemantics(
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: selected ? c.primaryMuted : Colors.transparent,
                border: Border(
                  left: BorderSide(
                      color: selected ? c.primary : Colors.transparent,
                      width: 3),
                ),
              ),
              child: Row(
                children: [
                  _MarkerGlyph(shape: shape, color: color),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                  if (keyCount > 0 && !compact)
                    Text(
                      '$keyCount',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: active ? c.primary : c.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GraphToolbar extends StatelessWidget {
  const _GraphToolbar({
    required this.strings,
    required this.param,
    required this.paramColor,
    required this.keys,
    required this.enabled,
    required this.hasAux,
    required this.canAdd,
    required this.onInterpolation,
    required this.onTangentMode,
    required this.onAddAtPlayhead,
    required this.onDelete,
    required this.onFit,
    required this.tableMode,
    required this.onTableMode,
  });

  final bool tableMode;
  final ValueChanged<bool> onTableMode;
  final GraphEditorStrings strings;
  final TransformParam param;
  final Color paramColor;
  final List<KeyframePoint> keys;
  final bool enabled;
  final bool hasAux;
  final bool canAdd;
  final ValueChanged<KeyframeInterpolation> onInterpolation;
  final ValueChanged<KeyframeTangentMode> onTangentMode;
  final VoidCallback onAddAtPlayhead;
  final VoidCallback onDelete;
  final VoidCallback onFit;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final s = strings;
    final hasSel = keys.isNotEmpty && enabled;
    final interps = {for (final k in keys) k.interpolation};
    final modes = {for (final k in keys) k.tangentMode};
    Widget chip(String key, String label, bool active, VoidCallback? onTap) {
      return Padding(
        padding: const EdgeInsets.only(right: 3),
        child: MergeSemantics(
          child: Semantics(
            button: true,
            selected: active,
            enabled: onTap != null,
            label: label,
            child: InkWell(
              key: ValueKey(key),
              borderRadius: BorderRadius.circular(4),
              onTap: onTap,
              child: ExcludeSemantics(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: active ? c.primaryMuted : Colors.transparent,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                        color: active ? c.primary : c.borderSubtle, width: 1),
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      color: onTap == null
                          ? c.textMuted
                          : (active ? c.primary : c.textSecondary),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget label(String text) => Padding(
          padding: const EdgeInsets.only(right: 5),
          child: Text(text,
              style: TextStyle(fontSize: 10.5, color: c.textMuted)),
        );

    Widget icon(String key, IconData data, String tip, VoidCallback? onTap,
            {Color? color}) =>
        IconButton(
          key: ValueKey(key),
          visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
          iconSize: 16,
          tooltip: tip,
          onPressed: onTap,
          icon: Icon(data, color: onTap == null ? null : color),
        );

    return Container(
      height: 30,
      decoration: BoxDecoration(
        color: c.surfaceElevated,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            chip('graph_view_graph', s.viewGraph, !tableMode,
                () => onTableMode(false)),
            chip('graph_view_table', s.viewTable, tableMode,
                () => onTableMode(true)),
            icon(
              'graph_keyboard_help',
              FluentIcons.keyboard_20_regular,
              s.keyboard,
              () => showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(s.keyboard),
                  content: SingleChildScrollView(child: Text(s.keyboardHelp)),
                  actions: [
                    TextButton(
                      autofocus: true,
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: Text(s.close),
                    ),
                  ],
                ),
              ),
            ),
            const VerticalDivider(width: 14, indent: 7, endIndent: 7),
            Container(
              width: 8,
              height: 8,
              decoration:
                  BoxDecoration(color: paramColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 5),
            Text(
              s.param(param),
              style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary),
            ),
            const VerticalDivider(width: 14, indent: 7, endIndent: 7),
            label(s.interpolation),
            for (final i in KeyframeInterpolation.values)
              chip('graph_interp_${i.name}', s.interp(i),
                  interps.length == 1 && interps.first == i,
                  hasSel ? () => onInterpolation(i) : null),
            const VerticalDivider(width: 14, indent: 7, endIndent: 7),
            label(s.tangents),
            for (final m in KeyframeTangentMode.values)
              chip('graph_mode_${m.name}', s.tangentMode(m),
                  modes.length == 1 && modes.first == m,
                  hasSel ? () => onTangentMode(m) : null),
            const VerticalDivider(width: 14, indent: 7, endIndent: 7),
            icon('graph_add_key', FluentIcons.add_20_regular,
                s.addKeyAtPlayhead, canAdd ? onAddAtPlayhead : null,
                color: c.warning),
            icon('graph_delete_keys', FluentIcons.delete_20_regular,
                s.deleteKeys, hasSel ? onDelete : null,
                color: c.danger),
            icon('graph_fit', FluentIcons.zoom_fit_20_regular, s.fit, onFit),
            if (hasAux) ...[
              const VerticalDivider(width: 14, indent: 7, endIndent: 7),
              Tooltip(
                key: const ValueKey('graph_aux_legend'),
                message: s.auxExplanation,
                child: Row(
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: paramColor, width: 1.5),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(s.auxLegend,
                        style:
                            TextStyle(fontSize: 10.5, color: c.textSecondary)),
                    const SizedBox(width: 3),
                    Icon(FluentIcons.info_16_regular,
                        size: 13, color: c.textMuted),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _GraphPainter extends CustomPainter {
  _GraphPainter({
    required this.layout,
    required this.param,
    required this.clipDurationUs,
    required this.baseValue,
    required this.frameUs,
    required this.palette,
    required this.strings,
    required this.selected,
    required this.hoverKeyId,
    required this.box,
    required this.focused,
    required this.dimmed,
    required this.activeKeyId,
    required this.handleOut,
  });

  final String? activeKeyId;
  final bool? handleOut;
  final GraphEditorLayout layout;
  final TransformParam param;
  final int clipDurationUs;
  final double baseValue;
  final int frameUs;
  final VexumiPalette palette;
  final GraphEditorStrings strings;
  final Set<String> selected;
  final String? hoverKeyId;
  final Rect? box;
  final bool focused;
  final bool dimmed;

  GraphGeometry get g => layout.geometry;

  static double _niceStep(double raw) {
    if (!(raw > 0)) return 1;
    final e = math.pow(10, (math.log(raw) / math.ln10).floor()).toDouble();
    final f = raw / e;
    return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 5 ? 5 : 10) * e;
  }

  void _text(Canvas canvas, String text, Offset at, Color color,
      {double size = 10, bool right = false}) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: size, color: color)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, right ? at - Offset(tp.width, 0) : at);
  }

  String _timeLabel(int us, double stepSec) {
    final totalSec = us / 1000000.0;
    final m = totalSec ~/ 60;
    final sec = totalSec - m * 60;
    final secText = stepSec < 1
        ? sec.toStringAsFixed(1).padLeft(4, '0')
        : sec.round().toString().padLeft(2, '0');
    final text = '$m:$secText';
    return strings.isRu ? text.replaceAll('.', ',') : text;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = palette;
    final rect = Offset.zero & size;
    canvas.clipRect(rect);
    canvas.drawRect(rect, Paint()..color = c.surface);

    // Clip range band.
    final x0 = g.xOfLocal(0);
    final x1 = g.xOfLocal(clipDurationUs);
    canvas.drawRect(
      Rect.fromLTRB(math.max(0, x0), GraphGeometry.rulerHeight,
          math.min(size.width, x1), size.height),
      Paint()..color = c.background,
    );

    // Value grid.
    final factor = switch (param) {
      TransformParam.scale ||
      TransformParam.scaleX ||
      TransformParam.scaleY ||
      TransformParam.opacity =>
        100.0,
      _ => 1.0,
    };
    final grid = Paint()
      ..color = c.borderSubtle
      ..strokeWidth = 1;
    final stepDisp =
        _niceStep((g.vMax - g.vMin) * factor / math.max(1, g.plotHeight / 36));
    final step = stepDisp / factor;
    var v = (g.vMin / step).ceil() * step;
    var guard = 0;
    while (v <= g.vMax && guard++ < 200) {
      final y = g.yOf(v);
      if (y >= GraphGeometry.rulerHeight) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
        _text(canvas, strings.value(param, v.abs() < step * 1e-6 ? 0 : v),
            Offset(4, y - 12), c.textMuted);
      }
      v += step;
    }

    // Time ruler and vertical grid.
    final ruler = Rect.fromLTWH(0, 0, size.width, GraphGeometry.rulerHeight);
    canvas.drawRect(ruler, Paint()..color = c.surfaceElevated);
    canvas.drawLine(Offset(0, ruler.bottom), Offset(size.width, ruler.bottom),
        Paint()..color = c.border);
    const steps = [0.04, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 15.0, 30.0, 60.0,
      120.0, 300.0, 600.0];
    final rawSec = 90 / g.pxPerSec;
    final stepSec = steps.firstWhere((s) => s >= rawSec, orElse: () => 600.0);
    final stepUs = (stepSec * 1000000).round();
    final firstUs = (g.timelineOfX(0) ~/ stepUs) * stepUs;
    guard = 0;
    for (var us = firstUs; guard++ < 400; us += stepUs) {
      final x = g.xOfTimeline(us);
      if (x > size.width) break;
      if (x < -1) continue;
      canvas.drawLine(Offset(x, ruler.bottom), Offset(x, size.height), grid);
      canvas.drawLine(Offset(x, ruler.bottom - 6), Offset(x, ruler.bottom),
          Paint()..color = c.textMuted);
      _text(canvas, _timeLabel(us, stepSec), Offset(x + 3, 4), c.textSecondary);
    }

    // Render limits of the engine (scale, opacity): dashed lines.
    final limits = switch (param) {
      TransformParam.scale ||
      TransformParam.scaleX ||
      TransformParam.scaleY =>
        [ClipTransform.minRenderScale, ClipTransform.maxRenderScale],
      TransformParam.opacity => [
          ClipTransform.minRenderOpacity,
          ClipTransform.maxRenderOpacity
        ],
      _ => const <double>[],
    };
    final limitPaint = Paint()
      ..color = c.danger.withValues(alpha: 0.55)
      ..strokeWidth = 1;
    for (final l in limits) {
      final y = g.yOf(l);
      if (y < g.plotTop - 8 || y > size.height) continue;
      for (var x = 0.0; x < size.width; x += 10) {
        canvas.drawLine(Offset(x, y), Offset(x + 5, y), limitPaint);
      }
    }

    final color = graphParamColor(c, param);
    final track = layout.track;
    final curvePaint = Paint()
      ..color = dimmed ? color.withValues(alpha: 0.5) : color
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;
    final xa = math.max(0.0, x0);
    final xb = math.min(size.width, x1);
    if (xb > xa) {
      if (track.isEmpty) {
        final y = g.yOf(baseValue);
        for (var x = xa; x < xb; x += 8) {
          canvas.drawLine(
              Offset(x, y), Offset(math.min(x + 4, xb), y), curvePaint);
        }
      } else {
        final curve = track.enabled ? track : track.copyWith(enabled: true);
        final xs = <double>[
          for (var x = xa; x < xb; x += 1) x,
          xb,
          for (final k in layout.keys)
            if (k.position.dx > xa && k.position.dx < xb) k.position.dx,
        ]..sort();
        final path = Path();
        var first = true;
        for (final x in xs) {
          final local = g.localOfX(x).round().clamp(0, clipDurationUs);
          final y = g.yOf(curve.evaluateAt(local, fallbackValue: baseValue));
          final yy = y.clamp(-1e5, 1e5).toDouble();
          if (first) {
            path.moveTo(x, yy);
            first = false;
          } else {
            path.lineTo(x, yy);
          }
        }
        canvas.drawPath(path, curvePaint);
      }
    }

    // Handles of selected keys.
    final handleLine = Paint()
      ..color = c.textSecondary
      ..strokeWidth = 1.2;
    final handleFill = Paint()..color = c.surface;
    final handleStroke = Paint()
      ..color = c.textPrimary
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final k in layout.keys) {
      for (final (out, h) in [(false, k.inHandle), (true, k.outHandle)]) {
        if (h == null) continue;
        canvas.drawLine(k.position, h, handleLine);
        canvas.drawCircle(h, 4, handleFill);
        canvas.drawCircle(h, 4, handleStroke);
        // Keyboard focus on a handle: a second ring.
        if (k.key.id == activeKeyId && handleOut == out) {
          canvas.drawCircle(h, 7.5, handleStroke);
        }
      }
    }

    // Keys: diamonds; auxiliary keys hollow circles; selection = larger
    // shape plus a ring (not colour alone).
    final keyFill = Paint()..color = color;
    final keyEdge = Paint()
      ..color = c.surface
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final ring = Paint()
      ..color = c.textPrimary
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    for (final k in layout.keys) {
      final sel = selected.contains(k.key.id);
      final hover = hoverKeyId == k.key.id;
      final r = sel ? 6.5 : (hover ? 5.5 : 4.5);
      if (k.isAuxiliary) {
        canvas.drawCircle(k.position, r, Paint()..color = c.surface);
        canvas.drawCircle(
            k.position,
            r,
            Paint()
              ..color = color
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.8);
        canvas.drawCircle(k.position, 1.4, keyFill);
      } else {
        _paintMarker(canvas, k.position, r, 4, keyFill, keyEdge);
      }
      if (sel) {
        canvas.drawCircle(k.position, r + 3, ring);
        // The keyboard cursor inside a multi-selection.
        if (selected.length > 1 && k.key.id == activeKeyId) {
          canvas.drawCircle(k.position, r + 6, ring);
        }
      }
    }

    if (box != null) {
      canvas.drawRect(box!, Paint()..color = c.primary.withValues(alpha: 0.12));
      canvas.drawRect(
          box!,
          Paint()
            ..color = c.primary
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1);
    }
    if (focused) {
      canvas.drawRect(
          rect.deflate(0.5),
          Paint()
            ..color = c.primary
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1);
    }
  }

  @override
  bool shouldRepaint(_GraphPainter old) =>
      old.layout.geometry != layout.geometry ||
      !identical(old.layout.track, layout.track) ||
      old.param != param ||
      old.clipDurationUs != clipDurationUs ||
      old.baseValue != baseValue ||
      old.palette != palette ||
      old.strings.isRu != strings.isRu ||
      old.hoverKeyId != hoverKeyId ||
      old.box != box ||
      old.focused != focused ||
      old.dimmed != dimmed ||
      old.activeKeyId != activeKeyId ||
      old.handleOut != handleOut ||
      !setEquals(old.selected, selected);
}

/// Playhead on its own layer: scrubbing repaints only this painter.
class _PlayheadPainter extends CustomPainter {
  _PlayheadPainter({
    required this.playheadUs,
    required this.geometry,
    required this.color,
  }) : super(repaint: playheadUs);

  final ValueListenable<int> playheadUs;
  final GraphGeometry geometry;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final x = geometry.xOfTimeline(playheadUs.value);
    if (x < -2 || x > size.width + 2) return;
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.5;
    canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
    canvas.drawPath(
      Path()
        ..moveTo(x - 5, 0)
        ..lineTo(x + 5, 0)
        ..lineTo(x, 7)
        ..close(),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_PlayheadPainter old) =>
      old.geometry != geometry ||
      old.color != color ||
      old.playheadUs != playheadUs;
}
