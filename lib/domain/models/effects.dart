import 'dart:ui';

import 'package:flutter/foundation.dart';

enum KeyframeInterpolation {
  hold,
  linear,
  easeIn,
  easeOut,
  easeInOut,

  /// Cubic Bezier segment shaped by the left key's [KeyframePoint.outTangent]
  /// and the right key's [KeyframePoint.inTangent].
  bezier;

  String get wireName => switch (this) {
        KeyframeInterpolation.hold => 'hold',
        KeyframeInterpolation.linear => 'linear',
        KeyframeInterpolation.easeIn => 'ease_in',
        KeyframeInterpolation.easeOut => 'ease_out',
        KeyframeInterpolation.easeInOut => 'ease_in_out',
        KeyframeInterpolation.bezier => 'bezier',
      };

  static KeyframeInterpolation fromWire(String? raw) => switch (raw) {
        'hold' => KeyframeInterpolation.hold,
        'ease_in' || 'easeIn' => KeyframeInterpolation.easeIn,
        'ease_out' || 'easeOut' => KeyframeInterpolation.easeOut,
        'ease_in_out' || 'easeInOut' => KeyframeInterpolation.easeInOut,
        'bezier' => KeyframeInterpolation.bezier,
        _ => KeyframeInterpolation.linear,
      };
}

/// Editor-only handle behaviour; the evaluators (Dart and C++) ignore it.
enum KeyframeTangentMode {
  auto,
  aligned,
  free;

  String get wireName => name;

  static KeyframeTangentMode? fromWire(Object? raw) => switch (raw) {
        'auto' => KeyframeTangentMode.auto,
        'aligned' => KeyframeTangentMode.aligned,
        'free' => KeyframeTangentMode.free,
        _ => null,
      };
}

/// Bezier handle of a keyframe.
///
/// [x] is a fraction (clamped to `[0, 1]` on evaluation) of the adjacent
/// segment's duration: the following segment for an out-tangent, the
/// preceding one (measured back from the key) for an in-tangent. Keeping time
/// relative keeps the curve a function of time and makes speed changes
/// shape-preserving. [y] is an absolute value offset in parameter units.
@immutable
class KeyframeTangent {
  const KeyframeTangent(this.x, this.y);

  final double x;
  final double y;

  Map<String, dynamic> toJson() => {'x': x, 'y': y};

  /// Returns `null` unless [raw] is an object with finite numeric `x` and `y`.
  static KeyframeTangent? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final x = raw['x'];
    final y = raw['y'];
    if (x is! num || y is! num) return null;
    final dx = x.toDouble();
    final dy = y.toDouble();
    if (!dx.isFinite || !dy.isFinite) return null;
    return KeyframeTangent(dx, dy);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is KeyframeTangent &&
          (other.x - x).abs() < 1e-9 &&
          (other.y - y).abs() < 1e-9);

  @override
  int get hashCode => Object.hash((x * 1000000).round(), (y * 1000000).round());
}

/// Curve math shared bit-for-bit with the C++ engine
/// (`native/vexumi_engine/src/core/timeline_model.cpp`). Any change here must
/// be mirrored there in the same operation order; the golden fixture
/// `test/fixtures/keyframe_curves_v1.json` checks parity.
abstract final class KeyframeCurveMath {
  static const double oneThird = 1.0 / 3.0;

  /// Solves `x(s) = t` for the time component of a cubic Bezier with
  /// control x values `0, x1, x2, 1` (`x1, x2` in `[0, 1]`, so `x(s)` is
  /// monotone). Newton (at most 8 iterations), then bisection (60 halvings)
  /// when Newton is too flat, leaves `[0, 1]` or does not converge.
  static double solveBezierParam(double t, double x1, double x2) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    final cx = 3.0 * x1;
    final bx = 3.0 * (x2 - x1) - cx;
    final ax = 1.0 - cx - bx;
    var s = t;
    for (var i = 0; i < 8; i++) {
      final err = ((ax * s + bx) * s + cx) * s - t;
      if (err == 0.0) return s;
      final d = (3.0 * ax * s + 2.0 * bx) * s + cx;
      if (d.abs() < 1e-6) break;
      final next = s - err / d;
      if (next < 0.0 || next > 1.0) break;
      if ((next - s).abs() < 1e-12) return next;
      s = next;
    }
    var lo = 0.0;
    var hi = 1.0;
    for (var i = 0; i < 60; i++) {
      final mid = 0.5 * (lo + hi);
      final x = ((ax * mid + bx) * mid + cx) * mid;
      if (x < t) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return 0.5 * (lo + hi);
  }

  /// Cubic Bernstein polynomial with control values `p0..p3` at [s].
  static double bezierValue(
      double p0, double p1, double p2, double p3, double s) {
    final mt = 1.0 - s;
    return mt * mt * mt * p0 +
        3.0 * mt * mt * s * p1 +
        3.0 * mt * s * s * p2 +
        s * s * s * p3;
  }

  /// Value of the Bezier segment `k0 -> k1` at normalized time [t].
  /// A missing handle is the linear-equivalent handle (`x = 1/3`, `y = ±Δv/3`).
  static double evaluateBezierSegment(
    double v0,
    KeyframeTangent? out,
    double v1,
    KeyframeTangent? inTangent,
    double t,
  ) {
    final dv = v1 - v0;
    final x1 = out == null ? oneThird : out.x.clamp(0.0, 1.0).toDouble();
    final y1 = v0 + (out == null ? dv / 3.0 : out.y);
    final inX =
        inTangent == null ? oneThird : inTangent.x.clamp(0.0, 1.0).toDouble();
    final y2 = v1 + (inTangent == null ? -dv / 3.0 : inTangent.y);
    final s = (x1 == oneThird && inX == oneThird)
        ? t
        : solveBezierParam(t, x1, 1.0 - inX);
    return bezierValue(v0, y1, y2, v1, s);
  }

  /// Exact Bezier handles reproducing a preset segment `v0 -> v1`: every
  /// preset is a cubic with time handles at 1/3 and 2/3. Returns `null` for
  /// [KeyframeInterpolation.hold] and [KeyframeInterpolation.bezier].
  static ({KeyframeTangent out, KeyframeTangent inTangent})? presetAsBezier(
    KeyframeInterpolation interpolation,
    double v0,
    double v1,
  ) {
    final dv = v1 - v0;
    final (double p1, double p2)? fractions = switch (interpolation) {
      KeyframeInterpolation.linear => (oneThird, 2.0 / 3.0),
      KeyframeInterpolation.easeIn => (0.0, oneThird),
      KeyframeInterpolation.easeOut => (2.0 / 3.0, 1.0),
      KeyframeInterpolation.easeInOut => (0.0, 1.0),
      KeyframeInterpolation.hold || KeyframeInterpolation.bezier => null,
    };
    if (fractions == null) return null;
    return (
      out: KeyframeTangent(oneThird, fractions.$1 * dv),
      inTangent: KeyframeTangent(oneThird, (fractions.$2 - 1.0) * dv),
    );
  }
}

/// Cubic Bezier form of the segment `k0 -> k1` in normalized time: control
/// times `0, x1, 1 - inX, 1`, absolute control values `v0, y1, y2, v1`.
/// Built exactly as [KeyframeCurveMath.evaluateBezierSegment] (bezier) or
/// [KeyframeCurveMath.presetAsBezier] (presets), so [paramAt] yields the
/// parameter the evaluator uses. Edit operations only; never evaluated.
class _SegmentCubic {
  const _SegmentCubic(this.v0, this.x1, this.y1, this.inX, this.y2, this.v1);

  final double v0;
  final double x1;
  final double y1;
  final double inX;
  final double y2;
  final double v1;

  double get x2 => 1.0 - inX;

  /// `x(s) == s`: the evaluator's fast path, exact for converted presets.
  bool get isLinearTime =>
      x1 == KeyframeCurveMath.oneThird && inX == KeyframeCurveMath.oneThird;

  /// `null` for hold (a step has no Bezier form).
  static _SegmentCubic? of(KeyframePoint k0, KeyframePoint k1) {
    if (k0.interpolation == KeyframeInterpolation.bezier) {
      final dv = k1.value - k0.value;
      final out = k0.outTangent;
      final inT = k1.inTangent;
      return _SegmentCubic(
        k0.value,
        out == null
            ? KeyframeCurveMath.oneThird
            : out.x.clamp(0.0, 1.0).toDouble(),
        k0.value + (out == null ? dv / 3.0 : out.y),
        inT == null
            ? KeyframeCurveMath.oneThird
            : inT.x.clamp(0.0, 1.0).toDouble(),
        k1.value + (inT == null ? -dv / 3.0 : inT.y),
        k1.value,
      );
    }
    final conv = KeyframeCurveMath.presetAsBezier(
        k0.interpolation, k0.value, k1.value);
    if (conv == null) return null;
    return _SegmentCubic(
      k0.value,
      conv.out.x,
      k0.value + conv.out.y,
      conv.inTangent.x,
      k1.value + conv.inTangent.y,
      k1.value,
    );
  }

  double paramAt(double t) => isLinearTime
      ? t.clamp(0.0, 1.0).toDouble()
      : KeyframeCurveMath.solveBezierParam(t, x1, x2);

  double timeAt(double s) => KeyframeCurveMath.bezierValue(0.0, x1, x2, 1.0, s);

  /// Parameter where `x'(s)` has its interior minimum (the curve moves
  /// fastest in value per unit time), or `null` when `x'` has none.
  /// Sub-pieces not containing it always have time handles in `[0, 1]`.
  double? get slowestTimeParam {
    final a = x1;
    final b = x2 - x1;
    final c = 1.0 - x2;
    final denom = a - 2.0 * b + c;
    if (denom <= 0.0) return null;
    final s = (a - b) / denom;
    return (s > 0.0 && s < 1.0) ? s : null;
  }

  /// Blossom (polar form) of a cubic with control values `p0..p3`;
  /// `f(a,a,a)` is the point at `a`, `f(a,a,b)`/`f(a,b,b)` are the inner
  /// control points of the piece `[a, b]` (generalized de Casteljau).
  static double _blossom(double p0, double p1, double p2, double p3, double a,
      double b, double c) {
    final q0 = p0 + (p1 - p0) * a;
    final q1 = p1 + (p2 - p1) * a;
    final q2 = p2 + (p3 - p2) * a;
    final r0 = q0 + (q1 - q0) * b;
    final r1 = q1 + (q2 - q1) * b;
    return r0 + (r1 - r0) * c;
  }

  /// Handles of the piece between parameters [a] < [b], renormalized to the
  /// piece's own time span. [exact] is false when a time handle had to be
  /// clamped into `[0, 1]` (the piece is then not representable exactly).
  ({KeyframeTangent out, KeyframeTangent inTangent, bool exact}) piece(
      double a, double b) {
    final ya = _blossom(v0, y1, y2, v1, a, a, a);
    final yq1 = _blossom(v0, y1, y2, v1, a, a, b);
    final yq2 = _blossom(v0, y1, y2, v1, a, b, b);
    final yb = _blossom(v0, y1, y2, v1, b, b, b);
    if (isLinearTime) {
      return (
        out: KeyframeTangent(KeyframeCurveMath.oneThird, yq1 - ya),
        inTangent: KeyframeTangent(KeyframeCurveMath.oneThird, yq2 - yb),
        exact: true,
      );
    }
    final xa = _blossom(0.0, x1, x2, 1.0, a, a, a);
    final xq1 = _blossom(0.0, x1, x2, 1.0, a, a, b);
    final xq2 = _blossom(0.0, x1, x2, 1.0, a, b, b);
    final xb = _blossom(0.0, x1, x2, 1.0, b, b, b);
    final dx = xb - xa;
    if (!(dx > 0.0)) {
      return (
        out: KeyframeTangent(KeyframeCurveMath.oneThird, (yb - ya) / 3.0),
        inTangent: KeyframeTangent(KeyframeCurveMath.oneThird, (ya - yb) / 3.0),
        exact: false,
      );
    }
    final ox = (xq1 - xa) / dx;
    final ix = (xb - xq2) / dx;
    const eps = 1e-12;
    final exact = ox >= -eps && ox <= 1.0 + eps && ix >= -eps && ix <= 1.0 + eps;
    return (
      out: KeyframeTangent(ox.clamp(0.0, 1.0).toDouble(), yq1 - ya),
      inTangent: KeyframeTangent(ix.clamp(0.0, 1.0).toDouble(), yq2 - yb),
      exact: exact,
    );
  }
}

enum TransformParam {
  posX,
  posY,
  scale,
  scaleX,
  scaleY,
  rotationDeg,
  opacity;
}

@immutable
class KeyframePoint {
  const KeyframePoint({
    required this.id,
    required this.offsetUs,
    required this.value,
    this.interpolation = KeyframeInterpolation.linear,
    this.outTangent,
    this.inTangent,
    this.tangentMode,
  });

  final String id;
  final int offsetUs;
  final double value;

  /// Interpolation of the segment that starts at this key.
  final KeyframeInterpolation interpolation;

  /// Handle into the following segment; used when [interpolation] is bezier.
  final KeyframeTangent? outTangent;

  /// Handle into the preceding segment; used when the previous key's
  /// interpolation is bezier.
  final KeyframeTangent? inTangent;

  /// Editor-only handle behaviour; `null` when never set.
  final KeyframeTangentMode? tangentMode;

  KeyframePoint copyWith({
    String? id,
    int? offsetUs,
    double? value,
    KeyframeInterpolation? interpolation,
    KeyframeTangent? outTangent,
    KeyframeTangent? inTangent,
    KeyframeTangentMode? tangentMode,
    bool clearTangents = false,
  }) {
    return KeyframePoint(
      id: id ?? this.id,
      offsetUs: offsetUs ?? this.offsetUs,
      value: value ?? this.value,
      interpolation: interpolation ?? this.interpolation,
      outTangent: outTangent ?? (clearTangents ? null : this.outTangent),
      inTangent: inTangent ?? (clearTangents ? null : this.inTangent),
      tangentMode: tangentMode ?? (clearTangents ? null : this.tangentMode),
    );
  }

  /// Keys without Bezier data serialize exactly as before stage 9.6.
  Map<String, dynamic> toJson() => {
        'id': id,
        'offsetUs': offsetUs,
        'value': value,
        'interpolation': interpolation.wireName,
        if (outTangent != null) 'outTangent': outTangent!.toJson(),
        if (inTangent != null) 'inTangent': inTangent!.toJson(),
        if (tangentMode != null) 'tangentMode': tangentMode!.wireName,
      };

  factory KeyframePoint.fromJson(Map<String, dynamic> json) {
    final offset =
        ((json['offsetUs'] as num?)?.toInt() ?? 0).clamp(0, 86400000000);
    return KeyframePoint(
      id: (json['id'] as String?) ?? 'kf_$offset',
      offsetUs: offset,
      value: (json['value'] as num?)?.toDouble() ?? 0.0,
      interpolation: KeyframeInterpolation.fromWire(
        json['interpolation'] as String?,
      ),
      outTangent: KeyframeTangent.tryParse(json['outTangent']),
      inTangent: KeyframeTangent.tryParse(json['inTangent']),
      tangentMode: KeyframeTangentMode.fromWire(json['tangentMode']),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is KeyframePoint &&
          other.id == id &&
          other.offsetUs == offsetUs &&
          (other.value - value).abs() < 1e-9 &&
          other.interpolation == interpolation &&
          other.outTangent == outTangent &&
          other.inTangent == inTangent &&
          other.tangentMode == tangentMode);

  @override
  int get hashCode => Object.hash(
        id,
        offsetUs,
        (value * 1000000).round(),
        interpolation,
        outTangent,
        inTangent,
        tangentMode,
      );
}

@immutable
class KeyframeTrack {
  const KeyframeTrack({
    this.enabled = true,
    this.keyframes = const <KeyframePoint>[],
  });

  factory KeyframeTrack.normalized({
    bool enabled = true,
    required Iterable<KeyframePoint> keyframes,
  }) {
    final byOffset = <int, KeyframePoint>{};
    for (final kf in keyframes) {
      final clampedOffset = kf.offsetUs < 0 ? 0 : kf.offsetUs;
      final existing = byOffset[clampedOffset];
      byOffset[clampedOffset] = kf.copyWith(
        id: existing?.id ?? kf.id,
        offsetUs: clampedOffset,
      );
    }
    final sorted = byOffset.values.toList(growable: false)
      ..sort((a, b) => a.offsetUs.compareTo(b.offsetUs));
    return KeyframeTrack(enabled: enabled, keyframes: sorted);
  }

  final bool enabled;
  final List<KeyframePoint> keyframes;

  bool get isEmpty => keyframes.isEmpty;
  bool get isNotEmpty => keyframes.isNotEmpty;
  bool get isActive => enabled && keyframes.isNotEmpty;

  KeyframeTrack copyWith({
    bool? enabled,
    List<KeyframePoint>? keyframes,
  }) {
    if (keyframes != null) {
      return KeyframeTrack.normalized(
        enabled: enabled ?? this.enabled,
        keyframes: keyframes,
      );
    }
    return KeyframeTrack(
      enabled: enabled ?? this.enabled,
      keyframes: this.keyframes,
    );
  }

  double evaluateAt(int localOffsetUs, {required double fallbackValue}) {
    if (!enabled || keyframes.isEmpty) return fallbackValue;
    if (keyframes.length == 1) return keyframes.first.value;
    if (localOffsetUs <= keyframes.first.offsetUs) {
      return keyframes.first.value;
    }
    if (localOffsetUs >= keyframes.last.offsetUs) {
      return keyframes.last.value;
    }

    // Offsets are strictly increasing (see [KeyframeTrack.normalized]), so
    // the segment with k0.offsetUs <= t < k1.offsetUs is found by bisection.
    var lo = 0;
    var hi = keyframes.length - 1;
    while (hi - lo > 1) {
      final mid = (lo + hi) >> 1;
      if (keyframes[mid].offsetUs <= localOffsetUs) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final k0 = keyframes[lo];
    final k1 = keyframes[hi];
    if (k0.interpolation == KeyframeInterpolation.hold) {
      return k0.value;
    }
    final span = k1.offsetUs - k0.offsetUs;
    if (span <= 0) return k1.value;
    final t = ((localOffsetUs - k0.offsetUs) / span).clamp(0.0, 1.0);
    if (k0.interpolation == KeyframeInterpolation.bezier) {
      return KeyframeCurveMath.evaluateBezierSegment(
        k0.value,
        k0.outTangent,
        k1.value,
        k1.inTangent,
        t,
      );
    }
    final u = switch (k0.interpolation) {
      KeyframeInterpolation.hold || KeyframeInterpolation.bezier => 0.0,
      KeyframeInterpolation.linear => t,
      KeyframeInterpolation.easeIn => t * t,
      KeyframeInterpolation.easeOut => 1.0 - (1.0 - t) * (1.0 - t),
      KeyframeInterpolation.easeInOut => t * t * (3.0 - 2.0 * t),
    };
    return k0.value + (k1.value - k0.value) * u;
  }

  KeyframePoint? keyframeAt(int localOffsetUs, {int toleranceUs = 500}) {
    if (keyframes.isEmpty) return null;
    KeyframePoint? best;
    var bestDist = toleranceUs + 1;
    for (final kf in keyframes) {
      final dist = (kf.offsetUs - localOffsetUs).abs();
      if (dist <= toleranceUs && dist < bestDist) {
        bestDist = dist;
        best = kf;
      }
    }
    return best;
  }

  KeyframePoint? previousKeyframeBefore(
    int localOffsetUs, {
    int toleranceUs = 500,
  }) {
    KeyframePoint? prev;
    for (final kf in keyframes) {
      if (kf.offsetUs < localOffsetUs - toleranceUs) {
        prev = kf;
      } else {
        break;
      }
    }
    return prev;
  }

  KeyframePoint? nextKeyframeAfter(
    int localOffsetUs, {
    int toleranceUs = 500,
  }) {
    for (final kf in keyframes) {
      if (kf.offsetUs > localOffsetUs + toleranceUs) {
        return kf;
      }
    }
    return null;
  }

  KeyframeTrack upsertKeyframe(
    KeyframePoint point, {
    int dedupToleranceUs = 500,
  }) {
    final clampedOffset = point.offsetUs < 0 ? 0 : point.offsetUs;
    final next = <KeyframePoint>[];
    var replaced = false;
    for (final kf in keyframes) {
      if ((kf.offsetUs - clampedOffset).abs() <= dedupToleranceUs) {
        if (!replaced) {
          next.add(point.copyWith(
            id: kf.id,
            offsetUs: clampedOffset,
          ));
          replaced = true;
        }
      } else {
        next.add(kf);
      }
    }
    if (!replaced) {
      next.add(point.copyWith(offsetUs: clampedOffset));
    }
    return KeyframeTrack.normalized(enabled: enabled, keyframes: next);
  }

  KeyframeTrack removeAtOffset(int localOffsetUs, {int toleranceUs = 500}) {
    final target = keyframeAt(localOffsetUs, toleranceUs: toleranceUs);
    if (target == null) return this;
    return removeById(target.id);
  }

  KeyframeTrack removeById(String id) {
    if (!keyframes.any((k) => k.id == id)) return this;
    return KeyframeTrack(
      enabled: enabled,
      keyframes: keyframes.where((k) => k.id != id).toList(growable: false),
    );
  }

  /// Raw curve value at [offsetUs], also for a disabled track (edit
  /// operations preserve the curve whether or not it is currently rendered).
  double _curveValueAt(int offsetUs) =>
      (enabled ? this : KeyframeTrack(keyframes: keyframes))
          .evaluateAt(offsetUs, fallbackValue: 0.0);

  int _indexOf(String id) => keyframes.indexWhere((k) => k.id == id);

  /// Inserts a key at every offset of [cutIds] (offset → new key id) lying
  /// strictly inside a segment, without changing the curve:
  /// - hold/linear: a plain key on the curve with the segment's
  ///   interpolation (exact);
  /// - ease presets and bezier: the segment is re-expressed as exact Bezier
  ///   pieces split at the parameter whose time is the cut (de Casteljau via
  ///   blossoming). A piece whose time handles would leave `[0, 1]` (only
  ///   possible around the point where `x'(s)` is smallest) gets an extra
  ///   key there, after which every piece is representable.
  /// Keys whose neighbours change keep their handles; an `auto`/`aligned`
  /// mode is settled (see [_settledMode]) so a later auto recomputation
  /// cannot move them. New exact-chain keys get [newKeyMode]; auxiliary
  /// keys are `aligned` (the curve is smooth there).
  List<KeyframePoint> _withCurvePreservingCuts(
    Map<int, String> cutIds, {
    KeyframeTangentMode? newKeyMode,
  }) {
    final keys = List<KeyframePoint>.of(keyframes);
    if (keys.length < 2 || cutIds.isEmpty) return keys;
    final sortedCuts = cutIds.keys.toList()..sort();
    final touched = <String>{};
    for (var i = keys.length - 2; i >= 0; i--) {
      final k0 = keys[i];
      final k1 = keys[i + 1];
      final inside = [
        for (final c in sortedCuts)
          if (c > k0.offsetUs && c < k1.offsetUs) c,
      ];
      if (inside.isEmpty) continue;
      touched
        ..add(k0.id)
        ..add(k1.id);
      final cubic = k0.interpolation == KeyframeInterpolation.linear
          ? null
          : _SegmentCubic.of(k0, k1);
      if (cubic == null) {
        keys.insertAll(i + 1, [
          for (final c in inside)
            KeyframePoint(
              id: cutIds[c]!,
              offsetUs: c,
              value: _curveValueAt(c),
              interpolation: k0.interpolation,
            ),
        ]);
        continue;
      }
      final chain = _exactPieces(cubic, k0.offsetUs, k1.offsetUs, inside);
      final offs = chain.offsets;
      keys[i] = k0.copyWith(
        interpolation: KeyframeInterpolation.bezier,
        outTangent: chain.outs.first,
      );
      keys[i + 1] = k1.copyWith(inTangent: chain.ins.last);
      keys.insertAll(i + 1, [
        for (var j = 1; j < offs.length - 1; j++)
          KeyframePoint(
            id: cutIds[offs[j]] ?? '${k0.id}_aux${offs[j]}',
            offsetUs: offs[j],
            value: _curveValueAt(offs[j]),
            interpolation: KeyframeInterpolation.bezier,
            inTangent: chain.ins[j - 1],
            outTangent: chain.outs[j],
            tangentMode: cutIds.containsKey(offs[j])
                ? newKeyMode
                : KeyframeTangentMode.aligned,
          ),
      ]);
    }
    for (var i = 0; i < keys.length; i++) {
      if (touched.contains(keys[i].id)) keys[i] = _settledMode(keys, i);
    }
    return keys;
  }

  /// Exact pieces of [cubic] (segment `o0 -> o1`) between consecutive
  /// offsets `o0, cuts..., o1`, plus at most one auxiliary cut (see
  /// [_withCurvePreservingCuts]).
  static ({
    List<int> offsets,
    List<KeyframeTangent> outs,
    List<KeyframeTangent> ins,
  }) _exactPieces(_SegmentCubic cubic, int o0, int o1, List<int> cuts) {
    final span = (o1 - o0).toDouble();
    final offsets = <int>[o0, ...cuts, o1];
    double paramOf(int o) => o == o0
        ? 0.0
        : (o == o1 ? 1.0 : cubic.paramAt((o - o0) / span));
    var params = [for (final o in offsets) paramOf(o)];
    List<({KeyframeTangent out, KeyframeTangent inTangent, bool exact})>
        build() => [
              for (var j = 0; j + 1 < params.length; j++)
                cubic.piece(params[j], params[j + 1]),
            ];
    var pieces = build();
    final sm = cubic.slowestTimeParam;
    if (sm != null) {
      for (var j = 0; j < pieces.length; j++) {
        if (pieces[j].exact || !(params[j] < sm && sm < params[j + 1])) {
          continue;
        }
        final aux = (o0 + cubic.timeAt(sm) * span).round();
        if (aux > offsets[j] && aux < offsets[j + 1]) {
          offsets.insert(j + 1, aux);
          params = [for (final o in offsets) paramOf(o)];
          pieces = build();
        }
        break;
      }
    }
    return (
      offsets: offsets,
      outs: [for (final p in pieces) p.out],
      ins: [for (final p in pieces) p.inTangent],
    );
  }

  /// Whether the handles of `keys[i]` are collinear (smooth) in time/value
  /// space. Missing handles, missing neighbours and zero-length handles count
  /// as collinear.
  static bool _handlesCollinear(List<KeyframePoint> keys, int i) {
    final k = keys[i];
    final out = k.outTangent;
    final inT = k.inTangent;
    if (out == null || inT == null || i == 0 || i + 1 >= keys.length) {
      return true;
    }
    final hPrev = (k.offsetUs - keys[i - 1].offsetUs).toDouble();
    final hNext = (keys[i + 1].offsetUs - k.offsetUs).toDouble();
    // Forward directions: out handle, and the curve arriving at the key.
    final ax = out.x * hNext;
    final ay = out.y;
    final bx = inT.x * hPrev;
    final by = -inT.y;
    if ((ax == 0.0 && ay == 0.0) || (bx == 0.0 && by == 0.0)) return true;
    final cross = ax * by - ay * bx;
    final scale = (ax * by).abs() + (ay * bx).abs();
    return cross.abs() <= 1e-9 * scale && ax * bx + ay * by > 0.0;
  }

  /// `auto` → `aligned` (or `free` if the handles are not collinear);
  /// `aligned` → `free` if not collinear. With [assignIfUnset] an unset mode
  /// is assigned the same way; otherwise it stays unset (legacy keys keep
  /// their JSON).
  static KeyframePoint _settledMode(List<KeyframePoint> keys, int i,
      {bool assignIfUnset = false}) {
    final k = keys[i];
    final mode = k.tangentMode;
    if (mode == KeyframeTangentMode.free) return k;
    if (mode == null && !assignIfUnset) return k;
    final next = _handlesCollinear(keys, i)
        ? KeyframeTangentMode.aligned
        : KeyframeTangentMode.free;
    return next == mode ? k : k.copyWith(tangentMode: next);
  }

  /// Inserts a key at [offsetUs] with id [id] without changing the curve
  /// (≤ 1e-9; see [_withCurvePreservingCuts]). Before the first or after the
  /// last key the curve is constant and stays so. Returns this when a key
  /// already sits at [offsetUs] or the track is empty.
  KeyframeTrack insertPreservingCurve(int offsetUs, {required String id}) {
    final offset = offsetUs < 0 ? 0 : offsetUs;
    if (keyframes.isEmpty || keyframes.any((k) => k.offsetUs == offset)) {
      return this;
    }
    if (offset < keyframes.first.offsetUs) {
      return KeyframeTrack(enabled: enabled, keyframes: [
        KeyframePoint(id: id, offsetUs: offset, value: keyframes.first.value),
        ...keyframes,
      ]);
    }
    if (offset > keyframes.last.offsetUs) {
      final keys = List<KeyframePoint>.of(keyframes);
      final last = keys.last;
      if (last.interpolation == KeyframeInterpolation.bezier) {
        // The new segment joins equal values; a flat out handle keeps it flat.
        keys[keys.length - 1] = last.copyWith(
            outTangent: const KeyframeTangent(KeyframeCurveMath.oneThird, 0.0));
      }
      keys.add(KeyframePoint(
        id: id,
        offsetUs: offset,
        value: last.value,
        interpolation: last.interpolation,
      ));
      keys[keys.length - 2] = _settledMode(keys, keys.length - 2);
      return KeyframeTrack(enabled: enabled, keyframes: keys);
    }
    return KeyframeTrack(
      enabled: enabled,
      keyframes: _withCurvePreservingCuts(
        {offset: id},
        newKeyMode: KeyframeTangentMode.aligned,
      ),
    );
  }

  /// Rewrites the handles of every `auto` key (no-op without such keys, so
  /// legacy tracks are untouched). Auto-clamped rule: slope 0 at the first
  /// and last key and at local extrema (neighbour secants of opposite sign
  /// or zero); otherwise the weighted harmonic mean of the neighbour secants
  /// (Fritsch–Butland/PCHIP), which is ≤ 3× either secant, so every segment
  /// between auto keys satisfies the Fritsch–Carlson monotonicity condition
  /// (no overshoot). Handle length is 1/3 of the adjacent segment. The
  /// result is written explicitly, so the C++ evaluator needs no auto rule.
  KeyframeTrack recomputeAutoTangents() {
    if (!keyframes.any((k) => k.tangentMode == KeyframeTangentMode.auto)) {
      return this;
    }
    final keys = List<KeyframePoint>.of(keyframes);
    final n = keys.length;
    for (var i = 0; i < n; i++) {
      final k = keys[i];
      if (k.tangentMode != KeyframeTangentMode.auto) continue;
      final hPrev =
          i > 0 ? (k.offsetUs - keyframes[i - 1].offsetUs).toDouble() : 0.0;
      final hNext = i + 1 < n
          ? (keyframes[i + 1].offsetUs - k.offsetUs).toDouble()
          : 0.0;
      var slope = 0.0;
      if (hPrev > 0.0 && hNext > 0.0) {
        final d0 = (k.value - keyframes[i - 1].value) / hPrev;
        final d1 = (keyframes[i + 1].value - k.value) / hNext;
        if (d0 * d1 > 0.0) {
          final w1 = 2.0 * hNext + hPrev;
          final w2 = hNext + 2.0 * hPrev;
          slope = (w1 + w2) / (w1 / d0 + w2 / d1);
        }
      }
      keys[i] = KeyframePoint(
        id: k.id,
        offsetUs: k.offsetUs,
        value: k.value,
        interpolation: k.interpolation,
        inTangent: hPrev > 0.0
            ? KeyframeTangent(KeyframeCurveMath.oneThird, -slope * hPrev / 3.0)
            : null,
        outTangent: hNext > 0.0
            ? KeyframeTangent(KeyframeCurveMath.oneThird, slope * hNext / 3.0)
            : null,
        tangentMode: KeyframeTangentMode.auto,
      );
    }
    return KeyframeTrack(enabled: enabled, keyframes: keys);
  }

  /// Makes the segment starting at key [id] a bezier segment. Preset
  /// segments convert exactly ([KeyframeCurveMath.presetAsBezier]), so the
  /// curve does not move; a hold step has no Bezier form and becomes the
  /// linear-equivalent curve. An unset tangent mode of the two keys is
  /// assigned (`aligned` when smooth, else `free`); `auto` keys are settled
  /// so their exact handles survive.
  KeyframeTrack withBezierFromPreset(String id) {
    final i = _indexOf(id);
    if (i < 0) return this;
    final keys = List<KeyframePoint>.of(keyframes);
    final k0 = keys[i];
    if (k0.interpolation == KeyframeInterpolation.bezier) return this;
    if (i + 1 >= keys.length) {
      keys[i] = k0.copyWith(interpolation: KeyframeInterpolation.bezier);
      return KeyframeTrack(enabled: enabled, keyframes: keys);
    }
    final k1 = keys[i + 1];
    final conv = KeyframeCurveMath.presetAsBezier(
      k0.interpolation == KeyframeInterpolation.hold
          ? KeyframeInterpolation.linear
          : k0.interpolation,
      k0.value,
      k1.value,
    )!;
    keys[i] = k0.copyWith(
      interpolation: KeyframeInterpolation.bezier,
      outTangent: conv.out,
    );
    keys[i + 1] = k1.copyWith(inTangent: conv.inTangent);
    keys[i] = _settledMode(keys, i, assignIfUnset: true);
    keys[i + 1] = _settledMode(keys, i + 1, assignIfUnset: true);
    return KeyframeTrack(enabled: enabled, keyframes: keys);
  }

  /// Sets the interpolation of the segment starting at key [id]. Choosing
  /// bezier converts without a jump ([withBezierFromPreset]); leaving bezier
  /// drops the segment's handles (`auto` keys get theirs recomputed).
  KeyframeTrack withInterpolation(String id, KeyframeInterpolation interp) {
    final i = _indexOf(id);
    if (i < 0 || keyframes[i].interpolation == interp) return this;
    if (interp == KeyframeInterpolation.bezier) return withBezierFromPreset(id);
    final keys = List<KeyframePoint>.of(keyframes);
    final k0 = keys[i];
    if (k0.interpolation == KeyframeInterpolation.bezier) {
      keys[i] = KeyframePoint(
        id: k0.id,
        offsetUs: k0.offsetUs,
        value: k0.value,
        interpolation: interp,
        inTangent: k0.inTangent,
        tangentMode: k0.tangentMode,
      );
      if (i + 1 < keys.length) {
        final k1 = keys[i + 1];
        keys[i + 1] = KeyframePoint(
          id: k1.id,
          offsetUs: k1.offsetUs,
          value: k1.value,
          interpolation: k1.interpolation,
          outTangent: k1.outTangent,
          tangentMode: k1.tangentMode,
        );
      }
    } else {
      keys[i] = k0.copyWith(interpolation: interp);
    }
    return KeyframeTrack(enabled: enabled, keyframes: keys)
        .recomputeAutoTangents();
  }

  /// Handle of `keys[i]` into the segment on [outSide], as the evaluator
  /// sees it (missing = linear-equivalent). `null` without that segment.
  static KeyframeTangent? _effectiveHandle(
      List<KeyframePoint> keys, int i, bool outSide) {
    final k = keys[i];
    if (outSide) {
      if (i + 1 >= keys.length) return null;
      return k.outTangent ??
          KeyframeTangent(
              KeyframeCurveMath.oneThird, (keys[i + 1].value - k.value) / 3.0);
    }
    if (i == 0) return null;
    return k.inTangent ??
        KeyframeTangent(
            KeyframeCurveMath.oneThird, (keys[i - 1].value - k.value) / 3.0);
  }

  /// Rotates the handle of `keys[i]` opposite to [fromOutSide] onto the line
  /// of the other one, keeping its time fraction (aligned mode).
  static KeyframePoint _alignedOpposite(
      List<KeyframePoint> keys, int i, bool fromOutSide) {
    final k = keys[i];
    final src = _effectiveHandle(keys, i, fromOutSide);
    final dst = _effectiveHandle(keys, i, !fromOutSide);
    if (src == null || dst == null) return k;
    final hPrev = (k.offsetUs - keys[i - 1].offsetUs).toDouble();
    final hNext = (keys[i + 1].offsetUs - k.offsetUs).toDouble();
    // Forward direction (dt, dv) of the source handle.
    final dt = src.x * (fromOutSide ? hNext : hPrev);
    final dv = fromOutSide ? src.y : -src.y;
    final KeyframeTangent aligned;
    if (dt > 0.0) {
      final slope = dv / dt;
      aligned = fromOutSide
          ? KeyframeTangent(dst.x, -slope * dst.x * hPrev)
          : KeyframeTangent(dst.x, slope * dst.x * hNext);
    } else {
      // Vertical source: the opposite handle points straight the other way.
      final len = dst.y.abs();
      aligned = fromOutSide
          ? KeyframeTangent(0.0, dv > 0.0 ? -len : len)
          : KeyframeTangent(0.0, dv > 0.0 ? len : -len);
    }
    return fromOutSide
        ? k.copyWith(inTangent: aligned)
        : k.copyWith(outTangent: aligned);
  }

  static KeyframeTangent _sanitizedHandle(KeyframeTangent t) =>
      KeyframeTangent(t.x.clamp(0.0, 1.0).toDouble(), t.y);

  /// Sets handles of key [id] (`x` clamped to `[0, 1]`). A non-bezier
  /// segment the edited handle lives in is first converted
  /// ([withBezierFromPreset]). Editing an `auto` key makes it `aligned`;
  /// [breakAlignment] makes it `free`. For an `aligned` key, editing one
  /// handle rotates the other onto the same line (keeping its time
  /// fraction) when that side is a bezier segment.
  KeyframeTrack withHandles(
    String id, {
    KeyframeTangent? inTangent,
    KeyframeTangent? outTangent,
    bool breakAlignment = false,
  }) {
    if (inTangent == null && outTangent == null) return this;
    var track = this;
    final i = _indexOf(id);
    if (i < 0) return this;
    if (outTangent != null &&
        i + 1 < keyframes.length &&
        keyframes[i].interpolation != KeyframeInterpolation.bezier) {
      track = track.withBezierFromPreset(id);
    }
    if (inTangent != null &&
        i > 0 &&
        track.keyframes[i - 1].interpolation != KeyframeInterpolation.bezier) {
      track = track.withBezierFromPreset(track.keyframes[i - 1].id);
    }
    final keys = List<KeyframePoint>.of(track.keyframes);
    final k = keys[i];
    var mode = k.tangentMode;
    if (breakAlignment) {
      mode = KeyframeTangentMode.free;
    } else if (mode == KeyframeTangentMode.auto) {
      mode = KeyframeTangentMode.aligned;
    }
    keys[i] = KeyframePoint(
      id: k.id,
      offsetUs: k.offsetUs,
      value: k.value,
      interpolation: k.interpolation,
      outTangent: outTangent == null ? k.outTangent : _sanitizedHandle(outTangent),
      inTangent: inTangent == null ? k.inTangent : _sanitizedHandle(inTangent),
      tangentMode: mode,
    );
    if (mode == KeyframeTangentMode.aligned &&
        (inTangent == null) != (outTangent == null)) {
      final fromOut = outTangent != null;
      final oppositeIsBezier = fromOut
          ? (i > 0 &&
              keys[i - 1].interpolation == KeyframeInterpolation.bezier)
          : (i + 1 < keys.length &&
              keys[i].interpolation == KeyframeInterpolation.bezier);
      if (oppositeIsBezier) keys[i] = _alignedOpposite(keys, i, fromOut);
    }
    return KeyframeTrack(enabled: enabled, keyframes: keys)
        .recomputeAutoTangents();
  }

  /// Sets the tangent mode of key [id]: `auto` recomputes its handles,
  /// `aligned` rotates the in handle onto the out handle's line when both
  /// sides are bezier segments, `free` only records the mode.
  KeyframeTrack withTangentMode(String id, KeyframeTangentMode mode) {
    final i = _indexOf(id);
    if (i < 0) return this;
    final keys = List<KeyframePoint>.of(keyframes);
    keys[i] = keys[i].copyWith(tangentMode: mode);
    if (mode == KeyframeTangentMode.aligned &&
        i > 0 &&
        i + 1 < keys.length &&
        keys[i].interpolation == KeyframeInterpolation.bezier &&
        keys[i - 1].interpolation == KeyframeInterpolation.bezier) {
      keys[i] = keys[i].copyWith(outTangent: _effectiveHandle(keys, i, true));
      keys[i] = _alignedOpposite(keys, i, true);
    }
    return KeyframeTrack(enabled: enabled, keyframes: keys)
        .recomputeAutoTangents();
  }

  /// Moves key [id] to [offsetUs] (kept strictly between its neighbours and
  /// ≥ 0, so keys never reorder or merge) and/or sets its [value]. Handles
  /// are time fractions and keep the key's shape; `auto` keys are
  /// recomputed.
  KeyframeTrack withMovedKey(String id, {int? offsetUs, double? value}) {
    final i = _indexOf(id);
    if (i < 0) return this;
    final keys = List<KeyframePoint>.of(keyframes);
    var offset = offsetUs ?? keys[i].offsetUs;
    final lo = i > 0 ? keys[i - 1].offsetUs + 1 : 0;
    final hi = i + 1 < keys.length ? keys[i + 1].offsetUs - 1 : offset;
    if (offset > hi) offset = hi;
    if (offset < lo) offset = lo;
    keys[i] = keys[i].copyWith(offsetUs: offset, value: value);
    return KeyframeTrack(enabled: enabled, keyframes: keys)
        .recomputeAutoTangents();
  }

  /// Adjusts keyframe offsets when a clip's start or duration changes by
  /// `[startDeltaUs, newDurationUs]` relative to the old clip start:
  /// - Shifting the clip head by `startDeltaUs` shifts all keyframe offsets by
  ///   `-startDeltaUs` so keyframes stay locked to the same media frame.
  /// - If a head or tail trim cuts across a keyframe segment, a key is placed
  ///   at the new boundary (`0` or `newDurationUs`) without changing the
  ///   curve: hold/linear segments keep their interpolation; ease and bezier
  ///   segments are re-expressed as exact Bezier pieces (see
  ///   [_withCurvePreservingCuts]), so values on the remaining source frames
  ///   are unchanged (≤ 1e-9).
  KeyframeTrack trimToRange({
    required int startDeltaUs,
    required int newDurationUs,
    required double fallbackValue,
  }) {
    if (keyframes.isEmpty || (startDeltaUs == 0 && keyframes.last.offsetUs <= newDurationUs)) {
      return this;
    }
    final endInOldUs = startDeltaUs + newDurationUs;
    final headId = '${keyframes.first.id}_head';
    final tailId = '${keyframes.last.id}_tail';
    final cuts = <int, String>{startDeltaUs: headId};
    if (newDurationUs >= 0) cuts.putIfAbsent(endInOldUs, () => tailId);
    final originalOffsets = {for (final k in keyframes) k.offsetUs};
    final keys = _withCurvePreservingCuts(cuts);

    final surviving = <KeyframePoint>[];
    for (final k in keys) {
      final shifted = k.offsetUs - startDeltaUs;
      if (shifted < 0 || shifted > newDurationUs) continue;
      final created = !originalOffsets.contains(k.offsetUs);
      if (created && k.offsetUs == startDeltaUs) {
        surviving.add(KeyframePoint(
          id: k.id,
          offsetUs: 0,
          value: k.value,
          interpolation: k.interpolation,
          outTangent: k.outTangent,
        ));
      } else if (created && k.offsetUs == endInOldUs) {
        surviving.add(KeyframePoint(
          id: k.id,
          offsetUs: newDurationUs,
          value: k.value,
          interpolation: keyframes.last.interpolation,
          inTangent: k.inTangent,
        ));
      } else {
        surviving.add(k.copyWith(offsetUs: shifted));
      }
    }
    if (surviving.isEmpty) {
      surviving.add(KeyframePoint(
        id: keyframes.first.id,
        offsetUs: 0,
        value: _curveValueAt(startDeltaUs),
        interpolation: keyframes.first.interpolation,
      ));
    }
    // The outermost keys may have lost a neighbour: freeze `auto` handles.
    surviving[0] = _settledMode(surviving, 0);
    surviving[surviving.length - 1] =
        _settledMode(surviving, surviving.length - 1);
    return KeyframeTrack.normalized(enabled: enabled, keyframes: surviving);
  }

  /// Rescales keyframe offsets proportionally when clip speed (and therefore
  /// clip timeline duration) changes.
  KeyframeTrack rescaleForSpeed({
    required double oldSpeed,
    required double newSpeed,
    int? maxDurationUs,
    int Function(int)? snapOffset,
  }) {
    if (keyframes.isEmpty ||
        oldSpeed <= 0 ||
        newSpeed <= 0 ||
        (oldSpeed - newSpeed).abs() < 1e-9) {
      return this;
    }
    final ratio = oldSpeed / newSpeed;
    final scaled = <KeyframePoint>[];
    for (final kf in keyframes) {
      var nextOffset = (kf.offsetUs * ratio).round();
      if (snapOffset != null) {
        nextOffset = snapOffset(nextOffset);
      }
      if (nextOffset < 0) nextOffset = 0;
      if (maxDurationUs != null && nextOffset > maxDurationUs) {
        nextOffset = maxDurationUs;
      }
      scaled.add(kf.copyWith(offsetUs: nextOffset));
    }
    return KeyframeTrack.normalized(enabled: enabled, keyframes: scaled);
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'keyframes': keyframes.map((k) => k.toJson()).toList(growable: false),
      };

  factory KeyframeTrack.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const KeyframeTrack();
    final rawList = json['keyframes'] as List<dynamic>?;
    if (rawList == null || rawList.isEmpty) {
      return KeyframeTrack(enabled: (json['enabled'] as bool?) ?? true);
    }
    return KeyframeTrack.normalized(
      enabled: (json['enabled'] as bool?) ?? true,
      keyframes: rawList
          .whereType<Map<String, dynamic>>()
          .map(KeyframePoint.fromJson),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is KeyframeTrack &&
          other.enabled == enabled &&
          listEquals(other.keyframes, keyframes));

  @override
  int get hashCode => Object.hash(enabled, Object.hashAll(keyframes));
}

@immutable
class ClipTransform {
  const ClipTransform({
    this.posX = 0.0,
    this.posY = 0.0,
    this.scaleX = 1.0,
    this.scaleY = 1.0,
    this.rotationDeg = 0.0,
    this.opacity = 1.0,
    this.posXTrack = const KeyframeTrack(),
    this.posYTrack = const KeyframeTrack(),
    this.scaleXTrack = const KeyframeTrack(),
    this.scaleYTrack = const KeyframeTrack(),
    this.rotationTrack = const KeyframeTrack(),
    this.opacityTrack = const KeyframeTrack(),
  });

  final double posX;
  final double posY;
  final double scaleX;
  final double scaleY;
  final double rotationDeg;
  final double opacity;

  final KeyframeTrack posXTrack;
  final KeyframeTrack posYTrack;
  final KeyframeTrack scaleXTrack;
  final KeyframeTrack scaleYTrack;
  final KeyframeTrack rotationTrack;
  final KeyframeTrack opacityTrack;

  bool get hasAnyKeyframes =>
      posXTrack.isNotEmpty ||
      posYTrack.isNotEmpty ||
      scaleXTrack.isNotEmpty ||
      scaleYTrack.isNotEmpty ||
      rotationTrack.isNotEmpty ||
      opacityTrack.isNotEmpty;

  bool get hasActiveKeyframes =>
      posXTrack.isActive ||
      posYTrack.isActive ||
      scaleXTrack.isActive ||
      scaleYTrack.isActive ||
      rotationTrack.isActive ||
      opacityTrack.isActive;

  /// Sorted deduplicated list of all keyframe offsets (relative to clip start)
  /// across all enabled tracks.
  List<int> get allKeyframeOffsetsUs {
    final offsets = <int>{
      if (posXTrack.isActive) ...posXTrack.keyframes.map((k) => k.offsetUs),
      if (posYTrack.isActive) ...posYTrack.keyframes.map((k) => k.offsetUs),
      if (scaleXTrack.isActive)
        ...scaleXTrack.keyframes.map((k) => k.offsetUs),
      if (scaleYTrack.isActive)
        ...scaleYTrack.keyframes.map((k) => k.offsetUs),
      if (rotationTrack.isActive)
        ...rotationTrack.keyframes.map((k) => k.offsetUs),
      if (opacityTrack.isActive)
        ...opacityTrack.keyframes.map((k) => k.offsetUs),
    };
    if (offsets.isEmpty) return const <int>[];
    return offsets.toList(growable: false)..sort();
  }

  double baseValueFor(TransformParam param) => switch (param) {
        TransformParam.posX => posX,
        TransformParam.posY => posY,
        TransformParam.scale || TransformParam.scaleX => scaleX,
        TransformParam.scaleY => scaleY,
        TransformParam.rotationDeg => rotationDeg,
        TransformParam.opacity => opacity,
      };

  KeyframeTrack trackFor(TransformParam param) => switch (param) {
        TransformParam.posX => posXTrack,
        TransformParam.posY => posYTrack,
        TransformParam.scale || TransformParam.scaleX => scaleXTrack,
        TransformParam.scaleY => scaleYTrack,
        TransformParam.rotationDeg => rotationTrack,
        TransformParam.opacity => opacityTrack,
      };

  /// Render limits applied by the C++ engine (`ClipTransform::evaluate_at`).
  /// Position and rotation are unbounded.
  static const double minRenderScale = 0.01;
  static const double maxRenderScale = 20.0;
  static const double minRenderOpacity = 0.0;
  static const double maxRenderOpacity = 1.0;

  /// Clamps [value] of [param] to the range the engine renders.
  static double clampRendered(TransformParam param, double value) =>
      switch (param) {
        TransformParam.scale ||
        TransformParam.scaleX ||
        TransformParam.scaleY =>
          value.clamp(minRenderScale, maxRenderScale),
        TransformParam.opacity =>
          value.clamp(minRenderOpacity, maxRenderOpacity),
        TransformParam.posX ||
        TransformParam.posY ||
        TransformParam.rotationDeg =>
          value,
      };

  /// Rendered value of [param] (curve value clamped like the engine).
  /// The raw, unclamped curve is `trackFor(param).evaluateAt(...)`.
  double evaluateParamAt(TransformParam param, int localOffsetUs) {
    return clampRendered(
      param,
      trackFor(param).evaluateAt(
        localOffsetUs,
        fallbackValue: baseValueFor(param),
      ),
    );
  }

  /// Rendered transform at [localOffsetUs]; identical to the engine's
  /// `ClipTransform::evaluate_at` (same curves, same clamps).
  ClipTransform evaluateAt(int localOffsetUs) {
    return copyWith(
      posX: evaluateParamAt(TransformParam.posX, localOffsetUs),
      posY: evaluateParamAt(TransformParam.posY, localOffsetUs),
      scaleX: evaluateParamAt(TransformParam.scaleX, localOffsetUs),
      scaleY: evaluateParamAt(TransformParam.scaleY, localOffsetUs),
      rotationDeg: evaluateParamAt(TransformParam.rotationDeg, localOffsetUs),
      opacity: evaluateParamAt(TransformParam.opacity, localOffsetUs),
    );
  }

  ClipTransform withTrack(TransformParam param, KeyframeTrack track) {
    return switch (param) {
      TransformParam.posX => copyWith(posXTrack: track),
      TransformParam.posY => copyWith(posYTrack: track),
      TransformParam.scale => copyWith(scaleXTrack: track, scaleYTrack: track),
      TransformParam.scaleX => copyWith(scaleXTrack: track),
      TransformParam.scaleY => copyWith(scaleYTrack: track),
      TransformParam.rotationDeg => copyWith(rotationTrack: track),
      TransformParam.opacity => copyWith(opacityTrack: track),
    };
  }

  ClipTransform withBaseValue(TransformParam param, double value) {
    return switch (param) {
      TransformParam.posX => copyWith(posX: value),
      TransformParam.posY => copyWith(posY: value),
      TransformParam.scale => copyWith(scaleX: value, scaleY: value),
      TransformParam.scaleX => copyWith(scaleX: value),
      TransformParam.scaleY => copyWith(scaleY: value),
      TransformParam.rotationDeg => copyWith(rotationDeg: value),
      TransformParam.opacity => copyWith(opacity: value),
    };
  }

  ClipTransform trimKeyframesToRange({
    required int startDeltaUs,
    required int newDurationUs,
  }) {
    if (!hasAnyKeyframes) return this;
    return copyWith(
      posXTrack: posXTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: posX,
      ),
      posYTrack: posYTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: posY,
      ),
      scaleXTrack: scaleXTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: scaleX,
      ),
      scaleYTrack: scaleYTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: scaleY,
      ),
      rotationTrack: rotationTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: rotationDeg,
      ),
      opacityTrack: opacityTrack.trimToRange(
        startDeltaUs: startDeltaUs,
        newDurationUs: newDurationUs,
        fallbackValue: opacity,
      ),
    );
  }

  ClipTransform rescaleKeyframesForSpeed({
    required double oldSpeed,
    required double newSpeed,
    int? maxDurationUs,
    int Function(int)? snapOffset,
  }) {
    if (!hasAnyKeyframes) return this;
    return copyWith(
      posXTrack: posXTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
      posYTrack: posYTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
      scaleXTrack: scaleXTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
      scaleYTrack: scaleYTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
      rotationTrack: rotationTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
      opacityTrack: opacityTrack.rescaleForSpeed(
        oldSpeed: oldSpeed,
        newSpeed: newSpeed,
        maxDurationUs: maxDurationUs,
        snapOffset: snapOffset,
      ),
    );
  }

  ClipTransform copyWith({
    double? posX,
    double? posY,
    double? scaleX,
    double? scaleY,
    double? rotationDeg,
    double? opacity,
    KeyframeTrack? posXTrack,
    KeyframeTrack? posYTrack,
    KeyframeTrack? scaleXTrack,
    KeyframeTrack? scaleYTrack,
    KeyframeTrack? rotationTrack,
    KeyframeTrack? opacityTrack,
  }) {
    return ClipTransform(
      posX: posX ?? this.posX,
      posY: posY ?? this.posY,
      scaleX: scaleX ?? this.scaleX,
      scaleY: scaleY ?? this.scaleY,
      rotationDeg: rotationDeg ?? this.rotationDeg,
      opacity: opacity ?? this.opacity,
      posXTrack: posXTrack ?? this.posXTrack,
      posYTrack: posYTrack ?? this.posYTrack,
      scaleXTrack: scaleXTrack ?? this.scaleXTrack,
      scaleYTrack: scaleYTrack ?? this.scaleYTrack,
      rotationTrack: rotationTrack ?? this.rotationTrack,
      opacityTrack: opacityTrack ?? this.opacityTrack,
    );
  }

  Map<String, dynamic> toJson() {
    final kfMap = <String, dynamic>{
      if (posXTrack.isNotEmpty || !posXTrack.enabled)
        'posX': posXTrack.toJson(),
      if (posYTrack.isNotEmpty || !posYTrack.enabled)
        'posY': posYTrack.toJson(),
      if (scaleXTrack.isNotEmpty || !scaleXTrack.enabled)
        'scaleX': scaleXTrack.toJson(),
      if (scaleYTrack.isNotEmpty || !scaleYTrack.enabled)
        'scaleY': scaleYTrack.toJson(),
      if (rotationTrack.isNotEmpty || !rotationTrack.enabled)
        'rotationDeg': rotationTrack.toJson(),
      if (opacityTrack.isNotEmpty || !opacityTrack.enabled)
        'opacity': opacityTrack.toJson(),
    };
    return {
      'posX': posX,
      'posY': posY,
      'scaleX': scaleX,
      'scaleY': scaleY,
      'rotationDeg': rotationDeg,
      'opacity': opacity,
      if (kfMap.isNotEmpty) 'keyframes': kfMap,
    };
  }

  factory ClipTransform.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ClipTransform();
    final kfJson = json['keyframes'] as Map<String, dynamic>?;
    return ClipTransform(
      posX: (json['posX'] as num?)?.toDouble() ?? 0.0,
      posY: (json['posY'] as num?)?.toDouble() ?? 0.0,
      scaleX: (json['scaleX'] as num?)?.toDouble() ?? 1.0,
      scaleY: (json['scaleY'] as num?)?.toDouble() ?? 1.0,
      rotationDeg: (json['rotationDeg'] as num?)?.toDouble() ?? 0.0,
      opacity: (json['opacity'] as num?)?.toDouble() ?? 1.0,
      posXTrack: KeyframeTrack.fromJson(
        kfJson?['posX'] as Map<String, dynamic>?,
      ),
      posYTrack: KeyframeTrack.fromJson(
        kfJson?['posY'] as Map<String, dynamic>?,
      ),
      scaleXTrack: KeyframeTrack.fromJson(
        kfJson?['scaleX'] as Map<String, dynamic>?,
      ),
      scaleYTrack: KeyframeTrack.fromJson(
        kfJson?['scaleY'] as Map<String, dynamic>?,
      ),
      rotationTrack: KeyframeTrack.fromJson(
        kfJson?['rotationDeg'] as Map<String, dynamic>?,
      ),
      opacityTrack: KeyframeTrack.fromJson(
        kfJson?['opacity'] as Map<String, dynamic>?,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ClipTransform &&
          (other.posX - posX).abs() < 1e-9 &&
          (other.posY - posY).abs() < 1e-9 &&
          (other.scaleX - scaleX).abs() < 1e-9 &&
          (other.scaleY - scaleY).abs() < 1e-9 &&
          (other.rotationDeg - rotationDeg).abs() < 1e-9 &&
          (other.opacity - opacity).abs() < 1e-9 &&
          other.posXTrack == posXTrack &&
          other.posYTrack == posYTrack &&
          other.scaleXTrack == scaleXTrack &&
          other.scaleYTrack == scaleYTrack &&
          other.rotationTrack == rotationTrack &&
          other.opacityTrack == opacityTrack);

  @override
  int get hashCode => Object.hash(
        (posX * 1e6).round(),
        (posY * 1e6).round(),
        (scaleX * 1e6).round(),
        (scaleY * 1e6).round(),
        (rotationDeg * 1e6).round(),
        (opacity * 1e6).round(),
        posXTrack,
        posYTrack,
        scaleXTrack,
        scaleYTrack,
        rotationTrack,
        opacityTrack,
      );
}

@immutable
class ClipCrop {
  const ClipCrop({
    this.left = 0.0,
    this.top = 0.0,
    this.right = 0.0,
    this.bottom = 0.0,
  });

  final double left;
  final double top;
  final double right;
  final double bottom;

  Rect get sourceRect => Rect.fromLTRB(left, top, 1 - right, 1 - bottom);

  factory ClipCrop.fromRect(Rect rect) => ClipCrop(
        left: rect.left,
        top: rect.top,
        right: 1 - rect.right,
        bottom: 1 - rect.bottom,
      );

  ClipCrop copyWith({
    double? left,
    double? top,
    double? right,
    double? bottom,
  }) {
    return ClipCrop(
      left: left ?? this.left,
      top: top ?? this.top,
      right: right ?? this.right,
      bottom: bottom ?? this.bottom,
    );
  }

  Map<String, dynamic> toJson() => {
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
      };

  factory ClipCrop.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ClipCrop();
    return ClipCrop(
      left: (json['left'] as num?)?.toDouble() ?? 0.0,
      top: (json['top'] as num?)?.toDouble() ?? 0.0,
      right: (json['right'] as num?)?.toDouble() ?? 0.0,
      bottom: (json['bottom'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

@immutable
class ClipPlacement {
  const ClipPlacement({
    this.rect = const Rect.fromLTWH(0, 0, 1, 1),
    this.fill = false,
  });

  final Rect rect;
  final bool fill;

  Map<String, dynamic> toJson() => {
        'x': rect.left,
        'y': rect.top,
        'width': rect.width,
        'height': rect.height,
        'fill': fill,
      };

  factory ClipPlacement.fromJson(Map<String, dynamic> json) {
    double read(String key, double fallback) {
      final value = json[key];
      return value is num && value.isFinite ? value.toDouble() : fallback;
    }

    final x = read('x', 0).clamp(0.0, 0.98);
    final y = read('y', 0).clamp(0.0, 0.98);
    return ClipPlacement(
      rect: Rect.fromLTWH(
        x,
        y,
        read('width', 1).clamp(0.02, 1 - x),
        read('height', 1).clamp(0.02, 1 - y),
      ),
      fill: json['fill'] == true,
    );
  }
}

@immutable
class ClipEffects {
  const ClipEffects({
    this.brightness = 0.0,
    this.contrast = 1.0,
    this.saturation = 1.0,
    this.blurRadius = 0.0,
    this.grayscale = 0.0,
  });

  final double brightness;
  final double contrast;
  final double saturation;
  final double blurRadius;
  final double grayscale;

  ClipEffects copyWith({
    double? brightness,
    double? contrast,
    double? saturation,
    double? blurRadius,
    double? grayscale,
  }) {
    return ClipEffects(
      brightness: brightness ?? this.brightness,
      contrast: contrast ?? this.contrast,
      saturation: saturation ?? this.saturation,
      blurRadius: blurRadius ?? this.blurRadius,
      grayscale: grayscale ?? this.grayscale,
    );
  }

  Map<String, dynamic> toJson() => {
        'brightness': brightness,
        'contrast': contrast,
        'saturation': saturation,
        'blurRadius': blurRadius,
        'grayscale': grayscale,
      };

  factory ClipEffects.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ClipEffects();
    return ClipEffects(
      brightness: (json['brightness'] as num?)?.toDouble() ?? 0.0,
      contrast: (json['contrast'] as num?)?.toDouble() ?? 1.0,
      saturation: (json['saturation'] as num?)?.toDouble() ?? 1.0,
      blurRadius: (json['blurRadius'] as num?)?.toDouble() ?? 0.0,
      grayscale: (json['grayscale'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

enum TransitionKind {
  none,
  crossDissolve,
  fadeBlack;

  String get wireName => switch (this) {
        TransitionKind.none => 'none',
        TransitionKind.crossDissolve => 'cross_dissolve',
        TransitionKind.fadeBlack => 'fade_black',
      };

  static TransitionKind fromWire(String? s) => switch (s) {
        'cross_dissolve' => TransitionKind.crossDissolve,
        'fade_black' => TransitionKind.fadeBlack,
        _ => TransitionKind.none,
      };
}

@immutable
class ClipTransition {
  const ClipTransition({
    this.kind = TransitionKind.none,
    this.durationUs = 0,
  });

  final TransitionKind kind;
  final int durationUs;

  ClipTransition copyWith({TransitionKind? kind, int? durationUs}) {
    return ClipTransition(
      kind: kind ?? this.kind,
      durationUs: durationUs ?? this.durationUs,
    );
  }

  Map<String, dynamic> toJson() => {
        'kind': kind.wireName,
        'durationUs': durationUs,
      };

  factory ClipTransition.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ClipTransition();
    return ClipTransition(
      kind: TransitionKind.fromWire(json['kind'] as String?),
      durationUs: (json['durationUs'] as int?) ?? 0,
    );
  }
}

enum TextAlignOption { left, center, right }

enum TextAnimationPreset {
  none,
  fadeIn,
  popUp,
  slideUp,
  wordHighlight,
}

@immutable
class SubtitleWordTiming {
  const SubtitleWordTiming({
    required this.word,
    required this.startOffsetUs,
    required this.endOffsetUs,
  });

  final String word;
  final int startOffsetUs;
  final int endOffsetUs;

  Map<String, dynamic> toJson() => {
        'word': word,
        'startOffsetUs': startOffsetUs,
        'endOffsetUs': endOffsetUs,
      };

  factory SubtitleWordTiming.fromJson(Map<String, dynamic> json) {
    return SubtitleWordTiming(
      word: json['word'] as String? ?? '',
      startOffsetUs: (json['startOffsetUs'] as int?) ?? 0,
      endOffsetUs: (json['endOffsetUs'] as int?) ?? 0,
    );
  }
}

@immutable
class ClipTextData {
  const ClipTextData({
    this.content = 'Vexumi Title',
    this.fontFamily = 'Segoe UI',
    this.fontSize = 64.0,
    this.colorArgb = 0xFFFFFFFF,
    this.align = TextAlignOption.center,
    this.shadowEnabled = true,
    this.shadowColorArgb = 0xCC000000,
    this.shadowOffsetX = 2.0,
    this.shadowOffsetY = 3.0,
    this.strokeEnabled = false,
    this.strokeColorArgb = 0xFF000000,
    this.strokeWidth = 2.0,
    this.animation = TextAnimationPreset.none,
    this.highlightColorArgb = 0xFF00C2FF,
    this.wordTimings = const [],
  });

  final String content;
  final String fontFamily;
  final double fontSize;
  final int colorArgb;
  final TextAlignOption align;
  final bool shadowEnabled;
  final int shadowColorArgb;
  final double shadowOffsetX;
  final double shadowOffsetY;
  final bool strokeEnabled;
  final int strokeColorArgb;
  final double strokeWidth;
  final TextAnimationPreset animation;
  final int highlightColorArgb;
  final List<SubtitleWordTiming> wordTimings;

  ClipTextData copyWith({
    String? content,
    String? fontFamily,
    double? fontSize,
    int? colorArgb,
    TextAlignOption? align,
    bool? shadowEnabled,
    int? shadowColorArgb,
    double? shadowOffsetX,
    double? shadowOffsetY,
    bool? strokeEnabled,
    int? strokeColorArgb,
    double? strokeWidth,
    TextAnimationPreset? animation,
    int? highlightColorArgb,
    List<SubtitleWordTiming>? wordTimings,
  }) {
    return ClipTextData(
      content: content ?? this.content,
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: fontSize ?? this.fontSize,
      colorArgb: colorArgb ?? this.colorArgb,
      align: align ?? this.align,
      shadowEnabled: shadowEnabled ?? this.shadowEnabled,
      shadowColorArgb: shadowColorArgb ?? this.shadowColorArgb,
      shadowOffsetX: shadowOffsetX ?? this.shadowOffsetX,
      shadowOffsetY: shadowOffsetY ?? this.shadowOffsetY,
      strokeEnabled: strokeEnabled ?? this.strokeEnabled,
      strokeColorArgb: strokeColorArgb ?? this.strokeColorArgb,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      animation: animation ?? this.animation,
      highlightColorArgb: highlightColorArgb ?? this.highlightColorArgb,
      wordTimings: wordTimings ?? this.wordTimings,
    );
  }

  Map<String, dynamic> toJson() => {
        'content': content,
        'fontFamily': fontFamily,
        'fontSize': fontSize,
        'colorArgb': colorArgb,
        'align': align.name,
        'shadowEnabled': shadowEnabled,
        'shadowColorArgb': shadowColorArgb,
        'shadowOffsetX': shadowOffsetX,
        'shadowOffsetY': shadowOffsetY,
        'strokeEnabled': strokeEnabled,
        'strokeColorArgb': strokeColorArgb,
        'strokeWidth': strokeWidth,
        'animation': animation.name,
        'highlightColorArgb': highlightColorArgb,
        if (wordTimings.isNotEmpty)
          'wordTimings': wordTimings.map((w) => w.toJson()).toList(),
      };

  factory ClipTextData.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ClipTextData();
    final alignStr = json['align'] as String? ?? 'center';
    final align = TextAlignOption.values.firstWhere(
      (e) => e.name == alignStr,
      orElse: () => TextAlignOption.center,
    );
    final animStr = json['animation'] as String? ?? 'none';
    final animation = TextAnimationPreset.values.firstWhere(
      (e) => e.name == animStr,
      orElse: () => TextAnimationPreset.none,
    );
    final rawWords = json['wordTimings'];
    final wordTimings = <SubtitleWordTiming>[];
    if (rawWords is List) {
      for (final item in rawWords) {
        if (item is Map<String, dynamic>) {
          wordTimings.add(SubtitleWordTiming.fromJson(item));
        }
      }
    }
    return ClipTextData(
      content: json['content'] as String? ?? 'Vexumi Title',
      fontFamily: json['fontFamily'] as String? ?? 'Segoe UI',
      fontSize: (json['fontSize'] as num?)?.toDouble() ?? 64.0,
      colorArgb: (json['colorArgb'] as int?) ?? 0xFFFFFFFF,
      align: align,
      shadowEnabled: (json['shadowEnabled'] as bool?) ?? true,
      shadowColorArgb: (json['shadowColorArgb'] as int?) ?? 0xCC000000,
      shadowOffsetX: (json['shadowOffsetX'] as num?)?.toDouble() ?? 2.0,
      shadowOffsetY: (json['shadowOffsetY'] as num?)?.toDouble() ?? 3.0,
      strokeEnabled: (json['strokeEnabled'] as bool?) ?? false,
      strokeColorArgb: (json['strokeColorArgb'] as int?) ?? 0xFF000000,
      strokeWidth: (json['strokeWidth'] as num?)?.toDouble() ?? 2.0,
      animation: animation,
      highlightColorArgb: (json['highlightColorArgb'] as int?) ?? 0xFF00C2FF,
      wordTimings: wordTimings,
    );
  }
}

/// Extensible catalog descriptor for effects/presets in the left Effects browser.
@immutable
class EffectPreset {
  const EffectPreset({
    required this.id,
    required this.nameEn,
    required this.nameRu,
    required this.apply,
  });

  final String id;
  final String nameEn;
  final String nameRu;
  final ClipEffects Function(ClipEffects current) apply;
}

final builtInEffectPresets = <EffectPreset>[
  EffectPreset(
    id: 'bright_boost',
    nameEn: 'Bright Boost',
    nameRu: 'Повысить яркость',
    apply: (c) => c.copyWith(brightness: (c.brightness + 0.15).clamp(-1.0, 1.0)),
  ),
  EffectPreset(
    id: 'vivid_contrast',
    nameEn: 'Vivid Contrast',
    nameRu: 'Насыщенный контраст',
    apply: (c) => c.copyWith(contrast: 1.25, saturation: 1.3),
  ),
  EffectPreset(
    id: 'bw_noir',
    nameEn: 'Black & White',
    nameRu: 'Чёрно-белый',
    apply: (c) => c.copyWith(grayscale: 1.0, contrast: 1.15),
  ),
  EffectPreset(
    id: 'soft_blur',
    nameEn: 'Soft Blur',
    nameRu: 'Мягкое размытие',
    apply: (c) => c.copyWith(blurRadius: 8.0),
  ),
  EffectPreset(
    id: 'reset_fx',
    nameEn: 'Reset Effects',
    nameRu: 'Сбросить эффекты',
    apply: (_) => const ClipEffects(),
  ),
];
