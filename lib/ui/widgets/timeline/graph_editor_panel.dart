// Graph editor (stage 9.6.3): the «Graphs» mode of the timeline panel.
//
// Shows the keyframe curve of one transform parameter of the selected clip
// on the timeline's own horizontal scale, scroll position and playhead.
// Every edit goes through ProjectNotifier: drags use the keyframe gesture
// API (one gesture = one Undo step, Esc rolls back, engine sync at most once
// per frame); toolbar/menu actions on several keys are one Undo step too.
//
// Geometry and hit testing live in [GraphEditorLayout], so per-key
// Semantics nodes and the key table (stage 9.6.4) can reuse them.
import 'dart:async';
import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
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
      return Semantics(
        button: true,
        selected: active,
        label: label,
        excludeSemantics: true,
        child: Tooltip(
          message: tip,
          child: InkWell(
            key: ValueKey(graph ? 'timeline_mode_graph' : 'timeline_mode_edit'),
            borderRadius: BorderRadius.circular(5),
            onTap: active ? null : () => onChanged(graph),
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
                      size: 14, color: active ? c.primary : c.textSecondary),
                  if (!compact) ...[
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                        color: active ? c.primary : c.textSecondary,
                      ),
                    ),
                  ],
                ],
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

/// Curve colour and marker shape (index into [_GraphMarker]) of a parameter;
/// the shape keeps parameters apart without relying on colour.
Color graphParamColor(VexumiPalette c, TransformParam p) => switch (p) {
      TransformParam.posX => c.primary,
      TransformParam.posY => c.success,
      TransformParam.scale || TransformParam.scaleX => c.warning,
      TransformParam.scaleY => c.secondary,
      TransformParam.rotationDeg => c.danger,
      TransformParam.opacity => c.textPrimary,
    };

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

  /// Currently shown parameter (tests, stage 9.6.4).
  TransformParam get parameter => _param;

  /// Selected key ids of the shown track (tests, stage 9.6.4).
  Set<String> get selectedKeyIds => Set.unmodifiable(_selected);

  /// Layout of the last frame (tests, stage 9.6.4 Semantics nodes).
  GraphEditorLayout? get layout => _layout;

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
      _vMin = _vMax = null;
    });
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

  // ------------------------------------------------------------- editing

  /// Applies [edit] to the shown track as one Undo step (through the
  /// gesture API, so a locked track refuses it).
  bool _applyBatch(
      String description, KeyframeTrack Function(KeyframeTrack t) edit) {
    final clip = _clip;
    if (clip == null) return false;
    if (!_notifier.beginKeyframeGesture(clip.id)) {
      setState(() => _statusOverride = _s.locked);
      return false;
    }
    final current = _clip!;
    _notifier.updateKeyframeGesture(current.copyWith(
      transform:
          current.transform.withTrack(_param, edit(_trackOf(current))),
    ));
    _notifier.commitKeyframeGesture(description: description);
    return true;
  }

  void setInterpolation(KeyframeInterpolation interp) {
    final ids = Set.of(_selected);
    if (ids.isEmpty) return;
    _applyBatch('Change keyframe interpolation', (t) {
      var next = t;
      for (final id in ids) {
        next = next.withInterpolation(id, interp);
      }
      return next;
    });
  }

  void setTangentMode(KeyframeTangentMode mode) {
    final ids = Set.of(_selected);
    if (ids.isEmpty) return;
    _applyBatch('Change tangent mode', (t) {
      var next = t;
      for (final id in ids) {
        next = next.withTangentMode(id, mode);
      }
      return next;
    });
  }

  void deleteSelected() {
    final ids = Set.of(_selected);
    if (ids.isEmpty) return;
    if (_applyBatch('Remove keyframes', (t) {
      var next = t;
      for (final id in ids) {
        next = next.removeById(id);
      }
      return next.recomputeAutoTangents();
    })) {
      setState(() => _selected = {});
    }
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
      }
    });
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
    final track = base.transform.trackFor(_param);
    final moving = track.keyframes.where((k) => _selected.contains(k.id)).toList()
      ..sort((a, b) => dtUs > 0
          ? b.offsetUs.compareTo(a.offsetUs)
          : a.offsetUs.compareTo(b.offsetUs));
    var clip = base;
    for (final k in moving) {
      clip = _notifier.withKeyframeMoved(clip, _param, k.id,
              offsetUs: dtUs == 0 ? null : k.offsetUs + dtUs,
              value: dy == 0 ? null : k.value + dv) ??
          clip;
    }
    return clip;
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
        break;
      case _DragKind.box:
        final rect = Rect.fromPoints(d.down, d.current);
        setState(() {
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

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final d = _drag;
    final gestureRunning = d != null && d.started && !d.cancelled;
    if (key == LogicalKeyboardKey.escape) {
      if (gestureRunning) {
        _notifier.cancelKeyframeGesture();
        d.cancelled = true;
        setState(() {});
        return KeyEventResult.handled;
      }
      if (_selected.isNotEmpty) {
        setState(() => _selected = {});
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // No Undo/Redo or other edits while a drag is in progress.
    if (gestureRunning) return KeyEventResult.handled;
    if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (_selected.isEmpty) return KeyEventResult.ignored;
      deleteSelected();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF &&
        !HardwareKeyboard.instance.isControlPressed) {
      fitView();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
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
    }
    final track = clip == null ? const KeyframeTrack() : _trackOf(clip);
    if (_selected.any((id) => !track.keyframes.any((k) => k.id == id))) {
      _selected = {
        for (final k in track.keyframes)
          if (_selected.contains(k.id)) k.id,
      };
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
              child: Stack(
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
                ],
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
        ),
        Expanded(child: body),
        SizedBox(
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
        Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.surfaceElevated,
            border: Border(top: BorderSide(color: c.borderSubtle)),
          ),
          child: Text(
            clip == null ? '' : _status(s, clip, track, locked),
            key: const ValueKey('graph_status'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: c.textSecondary),
          ),
        ),
      ],
    );

    return Row(children: [left, Expanded(child: right)]);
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
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      value: '$keyCount',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: selected ? c.primaryMuted : Colors.transparent,
            border: Border(
              left: BorderSide(
                  color: selected ? c.primary : Colors.transparent, width: 3),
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
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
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
  });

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
        child: Semantics(
          button: true,
          selected: active,
          enabled: onTap != null,
          label: label,
          excludeSemantics: true,
          child: InkWell(
            key: ValueKey(key),
            borderRadius: BorderRadius.circular(4),
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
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
  });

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
      for (final h in [k.inHandle, k.outHandle]) {
        if (h == null) continue;
        canvas.drawLine(k.position, h, handleLine);
        canvas.drawCircle(h, 4, handleFill);
        canvas.drawCircle(h, 4, handleStroke);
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
