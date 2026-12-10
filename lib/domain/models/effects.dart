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

  /// Adjusts keyframe offsets when a clip's start or duration changes by
  /// `[startDeltaUs, newDurationUs]` relative to the old clip start:
  /// - Shifting the clip head by `startDeltaUs` shifts all keyframe offsets by
  ///   `-startDeltaUs` so keyframes stay locked to the same media frame.
  /// - If a head or tail trim cuts across an active keyframe segment, bakes
  ///   the interpolated value at the new boundary (`0` or `newDurationUs`) so
  ///   the remaining animation curve never jumps.
  KeyframeTrack trimToRange({
    required int startDeltaUs,
    required int newDurationUs,
    required double fallbackValue,
  }) {
    if (keyframes.isEmpty || (startDeltaUs == 0 && keyframes.last.offsetUs <= newDurationUs)) {
      return this;
    }
    final endInOldUs = startDeltaUs + newDurationUs;
    final hadBeforeStart = keyframes.first.offsetUs < startDeltaUs;
    final hadAfterEnd = keyframes.last.offsetUs > endInOldUs;
    final valAtStart =
        evaluateAt(startDeltaUs, fallbackValue: fallbackValue);
    final valAtEnd =
        evaluateAt(endInOldUs, fallbackValue: fallbackValue);

    KeyframeInterpolation interpAtStart = KeyframeInterpolation.linear;
    for (final kf in keyframes) {
      if (kf.offsetUs <= startDeltaUs) {
        interpAtStart = kf.interpolation;
      } else {
        break;
      }
    }

    final surviving = <KeyframePoint>[];
    for (final kf in keyframes) {
      final shifted = kf.offsetUs - startDeltaUs;
      if (shifted >= 0 && shifted <= newDurationUs) {
        surviving.add(kf.copyWith(offsetUs: shifted));
      }
    }

    if (hadBeforeStart &&
        keyframes.last.offsetUs > startDeltaUs &&
        !surviving.any((k) => k.offsetUs == 0)) {
      surviving.add(KeyframePoint(
        id: '${keyframes.first.id}_head',
        offsetUs: 0,
        value: valAtStart,
        interpolation: interpAtStart,
      ));
    }
    if (hadAfterEnd &&
        keyframes.first.offsetUs < endInOldUs &&
        newDurationUs >= 0 &&
        !surviving.any((k) => k.offsetUs == newDurationUs)) {
      surviving.add(KeyframePoint(
        id: '${keyframes.last.id}_tail',
        offsetUs: newDurationUs,
        value: valAtEnd,
        interpolation: keyframes.last.interpolation,
      ));
    }
    if (surviving.isEmpty) {
      surviving.add(KeyframePoint(
        id: keyframes.first.id,
        offsetUs: 0,
        value: valAtStart,
        interpolation: keyframes.first.interpolation,
      ));
    }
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
