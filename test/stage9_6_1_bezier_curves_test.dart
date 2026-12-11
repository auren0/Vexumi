// Stage 9.6.1 — Bezier keyframe model & evaluator.
//
// The golden fixture test/fixtures/keyframe_curves_v1.json is shared with the
// C++ engine tests (native/vexumi_engine/tests/keyframe_curve_tests.cpp).
// Regenerate it only after an intentional evaluator change:
//   VEXUMI_UPDATE_KEYFRAME_GOLDEN=1 flutter test test/stage9_6_1_bezier_curves_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/domain/models/effects.dart';

const _fixturePath = 'test/fixtures/keyframe_curves_v1.json';
const _paramNames = [
  'posX',
  'posY',
  'scaleX',
  'scaleY',
  'rotationDeg',
  'opacity',
];

Map<String, dynamic> _kf(
  int offsetUs,
  double value,
  String? interpolation, {
  List<double>? out,
  List<double>? inT,
  Object? mode,
  Map<String, dynamic> extra = const {},
}) =>
    {
      'id': 'k$offsetUs',
      'offsetUs': offsetUs,
      'value': value,
      'interpolation': ?interpolation,
      if (out != null) 'outTangent': {'x': out[0], 'y': out[1]},
      if (inT != null) 'inTangent': {'x': inT[0], 'y': inT[1]},
      'tangentMode': ?mode,
      ...extra,
    };

Map<String, dynamic> _track(List<Map<String, dynamic>> keys,
        {bool enabled = true}) =>
    {'enabled': enabled, 'keyframes': keys};

Map<String, dynamic> _transform(
  Map<String, Map<String, dynamic>> tracks, {
  double posX = 0.0,
  double posY = 0.0,
  double scaleX = 1.0,
  double scaleY = 1.0,
  double rotationDeg = 0.0,
  double opacity = 1.0,
}) =>
    {
      'posX': posX,
      'posY': posY,
      'scaleX': scaleX,
      'scaleY': scaleY,
      'rotationDeg': rotationDeg,
      'opacity': opacity,
      if (tracks.isNotEmpty) 'keyframes': tracks,
    };

/// Deterministic LCG so the fixture never depends on dart:math internals.
class _Lcg {
  _Lcg(this._state);
  int _state;
  double next() {
    _state = (_state * 1103515245 + 12345) & 0x7fffffff;
    return _state / 0x7fffffff;
  }
}

const _presetKeys = [
  (0, 0.0, 'hold'),
  (400000, 0.25, 'linear'),
  (800000, -0.5, 'ease_in'),
  (1200000, 0.75, 'ease_out'),
  (1600000, 0.1, 'ease_in_out'),
  (2000000, 0.9, 'linear'),
];

List<Map<String, dynamic>> _presetsAsBezierKeys() {
  final keys = <Map<String, dynamic>>[];
  for (var i = 0; i < _presetKeys.length; i++) {
    final (off, v, interp) = _presetKeys[i];
    final prev = i > 0 ? _presetKeys[i - 1] : null;
    final next = i + 1 < _presetKeys.length ? _presetKeys[i + 1] : null;
    final outConv = next == null
        ? null
        : KeyframeCurveMath.presetAsBezier(
            KeyframeInterpolation.fromWire(interp), v, next.$2);
    final inConv = prev == null
        ? null
        : KeyframeCurveMath.presetAsBezier(
            KeyframeInterpolation.fromWire(prev.$3), prev.$2, v);
    keys.add(_kf(
      off,
      v,
      interp == 'hold' || outConv == null ? interp : 'bezier',
      out: outConv == null ? null : [outConv.out.x, outConv.out.y],
      inT: inConv == null ? null : [inConv.inTangent.x, inConv.inTangent.y],
    ));
  }
  return keys;
}

List<Map<String, dynamic>> _manyKeys() {
  final rnd = _Lcg(20261210);
  const interps = ['bezier', 'linear', 'ease_in', 'bezier', 'hold', 'bezier'];
  final keys = <Map<String, dynamic>>[];
  var off = 0;
  for (var i = 0; i < 120; i++) {
    final interp = interps[(rnd.next() * interps.length).floor() % 6];
    keys.add(_kf(
      off,
      (rnd.next() * 4.0 - 2.0),
      interp,
      out: [rnd.next() * 1.2 - 0.1, rnd.next() * 2.0 - 1.0],
      inT: [rnd.next() * 1.2 - 0.1, rnd.next() * 2.0 - 1.0],
      mode: 'free',
    ));
    off += 1000 + (rnd.next() * 200000).floor();
  }
  return keys;
}

/// Input definitions of the golden fixture (`transform` is raw project JSON).
List<({String name, Map<String, dynamic> transform, int durationUs})>
    _goldenCases() => [
          (
            name: 'legacy_all_presets',
            durationUs: 2000000,
            transform: _transform({
              'posX': _track([
                for (final (o, v, i) in _presetKeys) _kf(o, v, i),
              ]),
              'rotationDeg': _track([
                _kf(0, 0.0, 'easeIn'),
                _kf(500000, 90.0, 'easeOut'),
                _kf(1000000, -45.0, 'easeInOut'),
                _kf(1500000, 30.0, 'elastic'),
                _kf(1800000, 10.0, null),
                _kf(2000000, 0.0, 'linear'),
              ]),
              'opacity': _track([
                _kf(0, 0.0, 'ease_in_out'),
                _kf(1000000, 1.0, 'linear'),
              ]),
              'scaleX': _track([
                _kf(0, 1.0, 'linear'),
                _kf(2000000, 2.0, 'linear'),
              ]),
            }, posX: 0.1, opacity: 0.8),
          ),
          (
            name: 'presets_as_bezier',
            durationUs: 2000000,
            transform: _transform({
              'posX': _track(_presetsAsBezierKeys()),
            }),
          ),
          (
            name: 'bezier_default_handles',
            durationUs: 1500000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'bezier'),
                _kf(1000000, 1.0, 'bezier'),
                _kf(1500000, -1.0, 'linear'),
              ]),
            }),
          ),
          (
            name: 'bezier_zero_handles',
            durationUs: 1000000,
            transform: _transform({
              'posY': _track([
                _kf(0, -0.4, 'bezier', out: [0.0, 0.0]),
                _kf(1000000, 0.6, 'linear', inT: [0.0, 0.0]),
              ]),
            }),
          ),
          (
            name: 'bezier_extreme_x_handles',
            durationUs: 1000000,
            transform: _transform({
              'rotationDeg': _track([
                _kf(0, 0.0, 'bezier', out: [1.0, 50.0]),
                _kf(1000000, 90.0, 'linear', inT: [1.0, -20.0]),
              ]),
            }),
          ),
          (
            name: 'bezier_out_of_range_x',
            durationUs: 1000000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'bezier', out: [1.7, 0.3]),
                _kf(1000000, 1.0, 'linear', inT: [-0.4, 0.1]),
              ]),
            }),
          ),
          (
            name: 'bezier_overshoot_and_render_clamps',
            durationUs: 1000000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'bezier', out: [0.3, 1.2]),
                _kf(1000000, 1.0, 'linear', inT: [0.3, 0.6]),
              ]),
              'opacity': _track([
                _kf(0, 0.0, 'bezier', out: [0.3, 1.2]),
                _kf(1000000, 1.0, 'linear', inT: [0.3, 0.6]),
              ]),
              'scaleX': _track([
                _kf(0, 1.0, 'bezier', out: [0.2, -0.2]),
                _kf(1000000, 0.02, 'linear', inT: [0.4, -0.5]),
              ]),
              'scaleY': _track([
                _kf(0, 10.0, 'bezier', out: [0.5, 8.0]),
                _kf(1000000, 19.5, 'linear', inT: [0.2, 3.0]),
              ]),
            }),
          ),
          (
            name: 'bezier_flat_bump',
            durationUs: 800000,
            transform: _transform({
              'posY': _track([
                _kf(0, 0.2, 'bezier', out: [0.25, 0.6], mode: 'aligned'),
                _kf(800000, 0.2, 'hold', inT: [0.25, 0.6], mode: 'auto'),
              ]),
            }),
          ),
          (
            name: 'bezier_large_values',
            durationUs: 3000000,
            transform: _transform({
              'rotationDeg': _track([
                _kf(0, 0.0, 'bezier', out: [0.6, 3000.0]),
                _kf(1300000, 3600.0, 'bezier',
                    inT: [0.1, -10.0], out: [0.05, 0.0]),
                _kf(3000000, -1800.0, 'linear', inT: [0.9, 2500.0]),
              ]),
            }),
          ),
          (
            name: 'mixed_chain',
            durationUs: 2500000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'linear'),
                // inTangent ignored: previous key is linear.
                _kf(500000, 0.5, 'bezier',
                    inT: [0.5, 0.4], out: [0.4, -0.3]),
                _kf(1000000, -0.2, 'hold', inT: [0.2, 0.1]),
                _kf(1500000, 0.3, 'bezier', out: [0.7, 0.0]),
                _kf(2000000, 0.8, 'ease_in'),
                _kf(2500000, 0.0, 'linear'),
              ]),
            }),
          ),
          (
            name: 'malformed_and_unknown_fields',
            durationUs: 1000000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'bezier', mode: 'spline', extra: {
                  'outTangent': 'steep',
                  'futureField': {'a': 1},
                }),
                _kf(250000, 0.5, 'bezier', extra: {
                  'inTangent': [0.3, 0.2],
                  'outTangent': {'x': '0.5', 'y': 0.1},
                }),
                _kf(500000, 1.0, 'bezier', extra: {
                  'inTangent': {'x': 0.5},
                  'outTangent': {'x': 0.2, 'y': null},
                }),
                _kf(1000000, 0.0, 'linear', mode: 7),
              ]),
            }),
          ),
          (
            name: 'many_keys_binary_search',
            durationUs: 12000000,
            transform: _transform({
              'posY': _track(_manyKeys()),
            }),
          ),
          (
            name: 'base_values_and_disabled_track',
            durationUs: 1000000,
            transform: _transform({
              'opacity': _track([
                _kf(0, 0.0, 'linear'),
                _kf(1000000, 0.5, 'linear'),
              ], enabled: false),
            },
                posX: 3.0,
                scaleX: 0.0,
                scaleY: 25.0,
                rotationDeg: 720.0,
                opacity: 1.5),
          ),
          (
            name: 'duplicate_offsets_and_single_key',
            durationUs: 1000000,
            transform: _transform({
              'posX': _track([
                _kf(0, 0.0, 'bezier', out: [0.5, 0.5]),
                {
                  ..._kf(500000, 0.1, 'linear'),
                  'id': 'dup_first',
                },
                {
                  ..._kf(500000, 0.9, 'bezier', out: [0.1, 0.0]),
                  'id': 'dup_last',
                },
                _kf(1000000, 0.4, 'linear', inT: [0.6, 0.2]),
              ]),
              'rotationDeg': _track([_kf(400000, 15.0, 'bezier')]),
            }),
          ),
          // Stage 9.6.2: curves produced by the edit operations (exact
          // pieces with non-1/3 handles, an auxiliary key, auto tangents).
          (
            name: 'edit_trim_exact_pieces',
            durationUs: 530000,
            transform: _editedTrimTransform(),
          ),
          (
            name: 'edit_insert_auto_handles',
            durationUs: 1500000,
            transform: _editedCurveOpsTransform(),
          ),
        ];

/// Head trim inside an ease_in_out segment and tail trim at s ≈ 0.8 of a
/// 0.95/0.95-handle segment (needs the auxiliary key), plus a hold/linear
/// track.
Map<String, dynamic> _editedTrimTransform() {
  final base = ClipTransform.fromJson(_transform({
    'posX': _track([
      _kf(0, 0.0, 'ease_in_out'),
      _kf(300000, 1.0, 'bezier', out: [0.95, 0.8]),
      _kf(900000, -0.5, 'bezier', inT: [0.95, -0.6], out: [0.2, 0.3]),
      _kf(1400000, 0.4, 'ease_in'),
      _kf(2000000, 1.2, 'linear'),
    ]),
    'rotationDeg': _track([
      _kf(0, 10.0, 'hold'),
      _kf(400000, 40.0, 'linear'),
      _kf(1000000, -20.0, 'linear'),
    ]),
  }));
  return base
      .trimKeyframesToRange(startDeltaUs: 150000, newDurationUs: 530000)
      .toJson();
}

Map<String, dynamic> _editedCurveOpsTransform() {
  KeyframePoint k(String id, int o, double v, KeyframeInterpolation i,
          [KeyframeTangentMode? m = KeyframeTangentMode.auto]) =>
      KeyframePoint(
          id: id, offsetUs: o, value: v, interpolation: i, tangentMode: m);
  var t = KeyframeTrack.normalized(keyframes: [
    k('a', 0, 0.0, KeyframeInterpolation.bezier),
    k('b', 250000, 1.0, KeyframeInterpolation.bezier),
    k('c', 600000, 3.0, KeyframeInterpolation.bezier),
    k('d', 800000, 2.0, KeyframeInterpolation.easeOut),
    k('e', 1000000, 2.5, KeyframeInterpolation.bezier),
    k('f', 1500000, -1.0, KeyframeInterpolation.linear, null),
  ]).recomputeAutoTangents();
  t = t.insertPreservingCurve(420000, id: 'ins1');
  t = t.withBezierFromPreset('d');
  t = t.withHandles('e', outTangent: const KeyframeTangent(0.9, -2.0));
  t = t.insertPreservingCurve(1300000, id: 'ins2');
  return ClipTransform(posXTrack: t, rotationTrack: t).toJson();
}

List<int> _samplesFor(Map<String, dynamic> transform, int durationUs) {
  final set = <int>{-1000, durationUs + 1000};
  for (var i = 0; i <= 64; i++) {
    set.add((durationUs * i) ~/ 64);
  }
  final kfs = transform['keyframes'] as Map<String, dynamic>?;
  for (final track in kfs?.values ?? const <dynamic>[]) {
    for (final k in (track as Map)['keyframes'] as List) {
      final o = (k as Map)['offsetUs'] as int;
      set.addAll([o - 1, o, o + 1]);
    }
  }
  return set.toList()..sort();
}

Map<String, List<double>> _evaluateCase(
    Map<String, dynamic> transformJson, List<int> samples) {
  final tr = ClipTransform.fromJson(transformJson);
  final out = {for (final p in _paramNames) p: <double>[]};
  for (final t in samples) {
    final e = tr.evaluateAt(t);
    out['posX']!.add(e.posX);
    out['posY']!.add(e.posY);
    out['scaleX']!.add(e.scaleX);
    out['scaleY']!.add(e.scaleY);
    out['rotationDeg']!.add(e.rotationDeg);
    out['opacity']!.add(e.opacity);
  }
  return out;
}

Map<String, dynamic> _buildFixture() => {
      'format': 'vexumi-keyframe-curves',
      'version': 1,
      'tolerance': 1e-9,
      'note': 'Generated by test/stage9_6_1_bezier_curves_test.dart; '
          'expected = ClipTransform.evaluateAt (rendered, clamped).',
      'cases': [
        for (final c in _goldenCases())
          () {
            final samples = _samplesFor(c.transform, c.durationUs);
            return {
              'name': c.name,
              'transform': c.transform,
              'samplesUs': samples,
              'expected': _evaluateCase(c.transform, samples),
            };
          }(),
      ],
    };

/// Pre-9.6 evaluator (linear scan, presets only), copied verbatim in
/// behaviour, used to prove legacy curves evaluate bit-identically.
double _legacyEvaluate(KeyframeTrack track, int t, double fallback) {
  final keyframes = track.keyframes;
  if (!track.enabled || keyframes.isEmpty) return fallback;
  if (keyframes.length == 1) return keyframes.first.value;
  if (t <= keyframes.first.offsetUs) return keyframes.first.value;
  if (t >= keyframes.last.offsetUs) return keyframes.last.value;
  for (var i = 0; i < keyframes.length - 1; i++) {
    final k0 = keyframes[i];
    final k1 = keyframes[i + 1];
    if (t >= k0.offsetUs && t < k1.offsetUs) {
      if (k0.interpolation == KeyframeInterpolation.hold) return k0.value;
      final span = k1.offsetUs - k0.offsetUs;
      if (span <= 0) return k1.value;
      final u0 = ((t - k0.offsetUs) / span).clamp(0.0, 1.0);
      final u = switch (k0.interpolation) {
        KeyframeInterpolation.linear => u0,
        KeyframeInterpolation.easeIn => u0 * u0,
        KeyframeInterpolation.easeOut => 1.0 - (1.0 - u0) * (1.0 - u0),
        KeyframeInterpolation.easeInOut => u0 * u0 * (3.0 - 2.0 * u0),
        _ => throw StateError('not a legacy interpolation'),
      };
      return k0.value + (k1.value - k0.value) * u;
    }
  }
  return keyframes.last.value;
}

/// Independent reference: de Casteljau + 200-step bisection (different
/// algorithm and polynomial form from the evaluator under test).
double _deCasteljau(double p0, double p1, double p2, double p3, double s) {
  final a = p0 + (p1 - p0) * s;
  final b = p1 + (p2 - p1) * s;
  final c = p2 + (p3 - p2) * s;
  final d = a + (b - a) * s;
  final e = b + (c - b) * s;
  return d + (e - d) * s;
}

double _referenceSegment(double v0, double x1, double y1, double x2,
    double y2, double v1, double t) {
  var lo = 0.0;
  var hi = 1.0;
  for (var i = 0; i < 200; i++) {
    final mid = 0.5 * (lo + hi);
    if (_deCasteljau(0.0, x1, x2, 1.0, mid) < t) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return _deCasteljau(v0, y1, y2, v1, 0.5 * (lo + hi));
}

KeyframeTrack _bezierSegmentTrack(double v0, KeyframeTangent? out, double v1,
        KeyframeTangent? inT) =>
    KeyframeTrack.normalized(keyframes: [
      KeyframePoint(
        id: 'a',
        offsetUs: 0,
        value: v0,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: out,
      ),
      KeyframePoint(id: 'b', offsetUs: 1000000, value: v1, inTangent: inT),
    ]);

void main() {
  group('Stage 9.6.1 — golden fixture shared with C++', () {
    test('fixture inputs match definitions and Dart values match ≤1e-9',
        () {
      final file = File(_fixturePath);
      if (Platform.environment['VEXUMI_UPDATE_KEYFRAME_GOLDEN'] == '1') {
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(
            '${const JsonEncoder.withIndent(' ').convert(_buildFixture())}\n');
      }
      expect(file.existsSync(), isTrue, reason: 'missing $_fixturePath');
      final fixture =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(fixture['version'], 1);
      final tol = (fixture['tolerance'] as num).toDouble();
      expect(tol, lessThanOrEqualTo(1e-9));

      final cases = (fixture['cases'] as List).cast<Map<String, dynamic>>();
      final defs = _goldenCases();
      expect(cases.map((c) => c['name']), defs.map((d) => d.name));
      var compared = 0;
      for (var i = 0; i < defs.length; i++) {
        final c = cases[i];
        expect(jsonEncode(c['transform']), jsonEncode(defs[i].transform),
            reason: '${c['name']}: fixture input drifted from definition');
        final samples = (c['samplesUs'] as List).cast<int>();
        expect(samples, _samplesFor(defs[i].transform, defs[i].durationUs));
        final actual =
            _evaluateCase(c['transform'] as Map<String, dynamic>, samples);
        final expected = c['expected'] as Map<String, dynamic>;
        for (final p in _paramNames) {
          final exp = (expected[p] as List).cast<num>();
          expect(exp.length, samples.length);
          for (var j = 0; j < samples.length; j++) {
            expect((actual[p]![j] - exp[j]).abs(), lessThanOrEqualTo(tol),
                reason: '${c['name']} $p @${samples[j]}us');
            compared++;
          }
        }
      }
      expect(compared, greaterThan(5000));
    });
  });

  group('Stage 9.6.1 — compatibility with pre-9.6 projects', () {
    test('legacy transform JSON re-serializes byte-identically', () {
      final legacy = _goldenCases().first.transform;
      final restored = ClipTransform.fromJson(
          jsonDecode(jsonEncode(legacy)) as Map<String, dynamic>);
      // Unknown 'elastic' and missing interpolation normalize to 'linear'
      // and camelCase aliases to snake_case, exactly as before 9.6.
      final reencoded = jsonEncode(restored.toJson());
      expect(reencoded.contains('Tangent'), isFalse);
      expect(reencoded.contains('tangentMode'), isFalse);
      final canonical = ClipTransform.fromJson(
          jsonDecode(reencoded) as Map<String, dynamic>);
      expect(jsonEncode(canonical.toJson()), reencoded);
      expect(canonical, restored);

      const strictLegacy = {
        'posX': 0.1,
        'posY': 0.0,
        'scaleX': 1.0,
        'scaleY': 1.0,
        'rotationDeg': 0.0,
        'opacity': 0.8,
        'keyframes': {
          'posX': {
            'enabled': true,
            'keyframes': [
              {
                'id': 'a',
                'offsetUs': 0,
                'value': 0.0,
                'interpolation': 'ease_in_out'
              },
              {
                'id': 'b',
                'offsetUs': 2000000,
                'value': -0.65,
                'interpolation': 'hold'
              },
            ],
          },
          'opacity': {'enabled': false, 'keyframes': <Object>[]},
        },
      };
      expect(jsonEncode(ClipTransform.fromJson(strictLegacy).toJson()),
          jsonEncode(strictLegacy));
    });

    test('legacy curves evaluate bit-identically to the pre-9.6 evaluator',
        () {
      final rnd = _Lcg(91);
      const legacy = [
        KeyframeInterpolation.hold,
        KeyframeInterpolation.linear,
        KeyframeInterpolation.easeIn,
        KeyframeInterpolation.easeOut,
        KeyframeInterpolation.easeInOut,
      ];
      var checks = 0;
      for (var trackNo = 0; trackNo < 40; trackNo++) {
        final keys = <KeyframePoint>[];
        var off = (rnd.next() * 50000).floor();
        final n = 1 + (rnd.next() * 30).floor();
        for (var i = 0; i < n; i++) {
          keys.add(KeyframePoint(
            id: 'k$i',
            offsetUs: off,
            value: rnd.next() * 20.0 - 10.0,
            interpolation: legacy[(rnd.next() * 5).floor() % 5],
          ));
          off += 1 + (rnd.next() * 300000).floor();
        }
        final track = KeyframeTrack.normalized(keyframes: keys);
        for (var t = -5000; t <= off + 5000; t += 997) {
          final a = track.evaluateAt(t, fallbackValue: 0.5);
          final b = _legacyEvaluate(track, t, 0.5);
          expect(a == b, isTrue, reason: 'track $trackNo t=$t: $a != $b');
          checks++;
        }
        for (final k in track.keyframes) {
          for (final t in [k.offsetUs - 1, k.offsetUs, k.offsetUs + 1]) {
            expect(track.evaluateAt(t, fallbackValue: 0.5),
                _legacyEvaluate(track, t, 0.5));
          }
        }
      }
      expect(checks, greaterThan(10000));
    });
  });

  group('Stage 9.6.1 — Bezier serialization', () {
    test('bezier fields round-trip; keys without them emit nothing new', () {
      const p = KeyframePoint(
        id: 'p',
        offsetUs: 1000,
        value: 0.5,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: KeyframeTangent(0.25, -0.125),
        inTangent: KeyframeTangent(0.75, 2.5),
        tangentMode: KeyframeTangentMode.aligned,
      );
      final json = p.toJson();
      expect(json['interpolation'], 'bezier');
      expect(json['outTangent'], {'x': 0.25, 'y': -0.125});
      expect(json['inTangent'], {'x': 0.75, 'y': 2.5});
      expect(json['tangentMode'], 'aligned');
      final back = KeyframePoint.fromJson(
          jsonDecode(jsonEncode(json)) as Map<String, dynamic>);
      expect(back, p);
      expect(back.hashCode, p.hashCode);

      const plain = KeyframePoint(id: 'q', offsetUs: 0, value: 1.0);
      expect(plain.toJson().keys.toList(),
          ['id', 'offsetUs', 'value', 'interpolation']);
      for (final mode in KeyframeTangentMode.values) {
        expect(KeyframeTangentMode.fromWire(mode.wireName), mode);
      }
      expect(KeyframeInterpolation.fromWire('bezier'),
          KeyframeInterpolation.bezier);
      expect(KeyframeInterpolation.bezier.wireName, 'bezier');

      // copyWith keeps handles unless cleared explicitly.
      expect(p.copyWith(value: 1.0).outTangent, p.outTangent);
      final cleared = p.copyWith(clearTangents: true);
      expect(cleared.outTangent, isNull);
      expect(cleared.inTangent, isNull);
      expect(cleared.tangentMode, isNull);

      // Through ClipTransform and track normalization.
      final tr = ClipTransform(
          posXTrack: KeyframeTrack.normalized(keyframes: [
        p,
        const KeyframePoint(id: 'r', offsetUs: 9000, value: 0.0),
      ]));
      expect(
          ClipTransform.fromJson(
              jsonDecode(jsonEncode(tr.toJson())) as Map<String, dynamic>),
          tr);
    });

    test('malformed or unknown fields never break loading', () {
      final k = KeyframePoint.fromJson({
        'id': 'm',
        'offsetUs': 10,
        'value': 1.0,
        'interpolation': 'bezier',
        'outTangent': 'steep',
        'inTangent': [0.1, 0.2],
        'tangentMode': 'spline',
        'futureField': {'nested': true},
      });
      expect(k.interpolation, KeyframeInterpolation.bezier);
      expect(k.outTangent, isNull);
      expect(k.inTangent, isNull);
      expect(k.tangentMode, isNull);
      for (final bad in [
        {'x': '0.5', 'y': 0.1},
        {'x': 0.5},
        {'y': 0.5},
        {'x': 0.5, 'y': null},
        {'x': double.nan, 'y': 0.0},
        {'x': 0.2, 'y': double.infinity},
        42,
        null,
      ]) {
        expect(KeyframeTangent.tryParse(bad), isNull, reason: '$bad');
      }
      expect(KeyframeTangent.tryParse({'x': 1, 'y': -2}),
          const KeyframeTangent(1.0, -2.0));
      final tr = ClipTransform.fromJson(
          _goldenCases().firstWhere(
              (c) => c.name == 'malformed_and_unknown_fields').transform);
      expect(tr.posXTrack.keyframes.length, 4);
      expect(tr.posXTrack.keyframes.every((k) => k.outTangent == null),
          isTrue);
    });
  });

  group('Stage 9.6.1 — Bezier evaluator', () {
    test('every preset converts to exact Bezier handles (≤1e-12)', () {
      for (final interp in [
        KeyframeInterpolation.linear,
        KeyframeInterpolation.easeIn,
        KeyframeInterpolation.easeOut,
        KeyframeInterpolation.easeInOut,
      ]) {
        for (final (v0, v1) in [(0.0, 1.0), (-3.5, 12.25), (2.0, 2.0)]) {
          final conv = KeyframeCurveMath.presetAsBezier(interp, v0, v1)!;
          expect(conv.out.x, KeyframeCurveMath.oneThird);
          expect(conv.inTangent.x, KeyframeCurveMath.oneThird);
          final preset = KeyframeTrack.normalized(keyframes: [
            KeyframePoint(
                id: 'a', offsetUs: 0, value: v0, interpolation: interp),
            KeyframePoint(id: 'b', offsetUs: 1000000, value: v1),
          ]);
          final bez = _bezierSegmentTrack(v0, conv.out, v1, conv.inTangent);
          for (var i = 0; i <= 1000; i++) {
            final t = i * 1000;
            expect(
                (bez.evaluateAt(t, fallbackValue: 0) -
                        preset.evaluateAt(t, fallbackValue: 0))
                    .abs(),
                lessThanOrEqualTo(1e-12 * (1 + (v1 - v0).abs())),
                reason: '$interp ($v0→$v1) t=$t');
          }
        }
      }
      expect(KeyframeCurveMath.presetAsBezier(
          KeyframeInterpolation.hold, 0, 1), isNull);
      expect(KeyframeCurveMath.presetAsBezier(
          KeyframeInterpolation.bezier, 0, 1), isNull);
    });

    test('matches an independent reference for well-conditioned handles',
        () {
      final rnd = _Lcg(7);
      var cases = 0;
      while (cases < 300) {
        final x1 = rnd.next();
        final x2c = rnd.next();
        // Skip near-vertical spots where value is ill-conditioned in t.
        var minDx = double.infinity;
        for (var i = 0; i <= 200; i++) {
          final s = i / 200;
          final d = 3 * (1 - s) * (1 - s) * x1 +
              6 * (1 - s) * s * ((1 - x2c) - x1) +
              3 * s * s * (1 - (1 - x2c));
          if (d < minDx) minDx = d;
        }
        if (minDx < 0.05) continue;
        cases++;
        final v0 = rnd.next() * 10 - 5;
        final v1 = rnd.next() * 10 - 5;
        final y1 = rnd.next() * 6 - 3;
        final y2 = rnd.next() * 6 - 3;
        final track = _bezierSegmentTrack(
            v0, KeyframeTangent(x1, y1), v1, KeyframeTangent(x2c, y2));
        for (var i = 0; i <= 50; i++) {
          final t = i * 20000;
          final ref =
              _referenceSegment(v0, x1, v0 + y1, 1 - x2c, v1 + y2, v1, t / 1e6);
          expect((track.evaluateAt(t, fallbackValue: 0) - ref).abs(),
              lessThanOrEqualTo(1e-9),
              reason: 'x1=$x1 x2=${1 - x2c} t=$t');
        }
      }
    });

    test('solver residual stays tiny for all handle shapes incl. extremes',
        () {
      final rnd = _Lcg(3);
      final handles = <(double, double)>[
        (0, 0), (1, 1), (1, 0), (0, 1), (0.5, 0.5), (1e-9, 1 - 1e-9),
        for (var i = 0; i < 200; i++) (rnd.next(), rnd.next()),
      ];
      for (final (x1, x2) in handles) {
        for (var i = 0; i <= 400; i++) {
          final t = i / 400;
          final s = KeyframeCurveMath.solveBezierParam(t, x1, x2);
          expect(s, inInclusiveRange(0.0, 1.0));
          final x = _deCasteljau(0, x1, x2, 1, s);
          expect((x - t).abs(), lessThanOrEqualTo(1e-12),
              reason: 'x1=$x1 x2=$x2 t=$t');
        }
      }
      expect(KeyframeCurveMath.solveBezierParam(-0.5, 0.3, 0.7), 0.0);
      expect(KeyframeCurveMath.solveBezierParam(1.5, 0.3, 0.7), 1.0);
    });

    test('edge cases: zero, default, extreme and out-of-range handles', () {
      double at(KeyframeTrack tr, int t) => tr.evaluateAt(t, fallbackValue: 0);
      final linear = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(id: 'a', offsetUs: 0, value: -0.4),
        KeyframePoint(id: 'b', offsetUs: 1000000, value: 0.6),
      ]);
      // Zero-length handles: x(s) and y(s) share the same smoothstep shape,
      // so the curve is exactly the straight line.
      final zero = _bezierSegmentTrack(-0.4, const KeyframeTangent(0, 0), 0.6,
          const KeyframeTangent(0, 0));
      // Missing handles = linear-equivalent handles.
      final dflt = _bezierSegmentTrack(-0.4, null, 0.6, null);
      for (var t = 0; t <= 1000000; t += 5000) {
        expect((at(zero, t) - at(linear, t)).abs(), lessThanOrEqualTo(1e-12));
        expect((at(dflt, t) - at(linear, t)).abs(), lessThanOrEqualTo(1e-12));
      }
      // Endpoints are exact and continuous for any handles.
      final wild = _bezierSegmentTrack(2.0, const KeyframeTangent(1, 9), -3.0,
          const KeyframeTangent(1, -9));
      expect(at(wild, 0), 2.0);
      expect(at(wild, 1000000), -3.0);
      expect((at(wild, 999999) - -3.0).abs(), lessThan(1e-3));
      // x = 1 / x = 1: symmetric, so t = 0.5 is s = 0.5 exactly.
      final ext = _bezierSegmentTrack(0.0, const KeyframeTangent(1, 0), 1.0,
          const KeyframeTangent(1, 0));
      expect(at(ext, 500000), closeTo(0.5, 1e-15));
      // Out-of-range x clamps to [0, 1].
      final over = _bezierSegmentTrack(0.0, const KeyframeTangent(1.7, 0.3),
          1.0, const KeyframeTangent(-0.4, 0.1));
      final clamped = _bezierSegmentTrack(0.0, const KeyframeTangent(1, 0.3),
          1.0, const KeyframeTangent(0, 0.1));
      for (var t = 0; t <= 1000000; t += 10000) {
        expect(at(over, t), at(clamped, t));
      }
      // The right key's inTangent only matters after a bezier key.
      final linThenIn = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(id: 'a', offsetUs: 0, value: 0),
        KeyframePoint(
            id: 'b',
            offsetUs: 1000000,
            value: 1,
            inTangent: KeyframeTangent(0.9, 5)),
      ]);
      expect(at(linThenIn, 250000), 0.25);
    });

    test('rendered values use the engine clamps; raw curves stay unclamped',
        () {
      final c = _goldenCases()
          .firstWhere((c) => c.name == 'bezier_overshoot_and_render_clamps');
      final tr = ClipTransform.fromJson(c.transform);
      var sawOvershoot = false;
      var sawScaleLow = false;
      var sawScaleHigh = false;
      for (var t = 0; t <= 1000000; t += 10000) {
        final rawOpacity =
            tr.opacityTrack.evaluateAt(t, fallbackValue: tr.opacity);
        final rawScaleX =
            tr.scaleXTrack.evaluateAt(t, fallbackValue: tr.scaleX);
        final rawScaleY =
            tr.scaleYTrack.evaluateAt(t, fallbackValue: tr.scaleY);
        final e = tr.evaluateAt(t);
        sawOvershoot |= rawOpacity > 1.0;
        sawScaleLow |= rawScaleX < ClipTransform.minRenderScale;
        sawScaleHigh |= rawScaleY > ClipTransform.maxRenderScale;
        expect(e.opacity, rawOpacity.clamp(0.0, 1.0));
        expect(e.scaleX, rawScaleX.clamp(0.01, 20.0));
        expect(e.scaleY, rawScaleY.clamp(0.01, 20.0));
        expect(e.posX, tr.posXTrack.evaluateAt(t, fallbackValue: tr.posX));
        expect(tr.evaluateParamAt(TransformParam.opacity, t), e.opacity);
        expect(tr.evaluateParamAt(TransformParam.scale, t), e.scaleX);
      }
      expect(sawOvershoot && sawScaleLow && sawScaleHigh, isTrue);

      const base = ClipTransform(
          posX: 3.0, scaleX: 0.0, scaleY: 25.0, rotationDeg: 720, opacity: 1.5);
      final e = base.evaluateAt(0);
      expect(e.posX, 3.0);
      expect(e.rotationDeg, 720.0);
      expect(e.scaleX, 0.01);
      expect(e.scaleY, 20.0);
      expect(e.opacity, 1.0);
    });

    test('binary search equals a linear scan on a 120-key mixed track', () {
      final tr = ClipTransform.fromJson(_goldenCases()
          .firstWhere((c) => c.name == 'many_keys_binary_search')
          .transform);
      final keys = tr.posYTrack.keyframes;
      expect(keys.length, 120);
      double scan(int t) {
        if (t <= keys.first.offsetUs) return keys.first.value;
        if (t >= keys.last.offsetUs) return keys.last.value;
        for (var i = 0; i < keys.length - 1; i++) {
          if (t >= keys[i].offsetUs && t < keys[i + 1].offsetUs) {
            return KeyframeTrack.normalized(
                    keyframes: [keys[i], keys[i + 1]])
                .evaluateAt(t, fallbackValue: 0);
          }
        }
        throw StateError('unreachable');
      }

      for (var t = -10; t <= keys.last.offsetUs + 10; t += 3331) {
        expect(tr.posYTrack.evaluateAt(t, fallbackValue: 0), scan(t));
      }
    });
  });
}
