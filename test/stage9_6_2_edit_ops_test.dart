// Stage 9.6.2 — keyframe edit operations: curve-preserving insert, trim and
// split (de Casteljau / exact Bezier pieces, ease → Bezier), auto tangents,
// aligned/free handles, preset → Bezier without a jump, one Undo step per
// operation or gesture, serialization and legacy projects.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

const _tol = 1e-9;

/// Deterministic LCG (no dependence on dart:math internals).
class _Lcg {
  _Lcg(this._state);
  int _state;
  double next() {
    _state = (_state * 1103515245 + 12345) & 0x7fffffff;
    return _state / 0x7fffffff;
  }

  int nextInt(int max) => (next() * max).floor().clamp(0, max - 1);
}

const _interps = [
  KeyframeInterpolation.bezier,
  KeyframeInterpolation.bezier,
  KeyframeInterpolation.bezier,
  KeyframeInterpolation.easeIn,
  KeyframeInterpolation.easeOut,
  KeyframeInterpolation.easeInOut,
  KeyframeInterpolation.linear,
  KeyframeInterpolation.hold,
];

/// Time handle in [0, 0.97] with exact 0 and (on one side only) exact 1:
/// `x1 = 1, inX = 1` would make x'(s) vanish to second order, where any
/// evaluation is ill-conditioned (not a property of the edit operations).
double _handleX(_Lcg r, {required bool allowOne}) {
  final u = r.next();
  if (u < 0.08) return 0.0;
  if (allowOne && u > 0.94) return 1.0;
  return r.next() * 0.97;
}

KeyframeTrack _randomTrack(_Lcg r, {int keys = 7, bool enabled = true}) {
  final list = <KeyframePoint>[];
  var offset = r.nextInt(100000);
  for (var i = 0; i < keys; i++) {
    final interp = _interps[r.nextInt(_interps.length)];
    list.add(KeyframePoint(
      id: 'k$i',
      offsetUs: offset,
      value: r.next() * 4.0 - 2.0,
      interpolation: interp,
      outTangent: r.next() < 0.15
          ? null
          : KeyframeTangent(_handleX(r, allowOne: true), r.next() * 3 - 1.5),
      inTangent: r.next() < 0.15
          ? null
          : KeyframeTangent(_handleX(r, allowOne: false), r.next() * 3 - 1.5),
      tangentMode: KeyframeTangentMode.free,
    ));
    offset += 40000 + r.nextInt(600000);
  }
  return KeyframeTrack.normalized(enabled: enabled, keyframes: list);
}

/// Sample offsets covering [from, to] densely plus every key ±1 µs.
List<int> _samples(Iterable<KeyframeTrack> tracks, int from, int to) {
  final set = <int>{from, to};
  final step = ((to - from) ~/ 3000).clamp(1, 1 << 30);
  for (var t = from; t <= to; t += step) {
    set.add(t);
  }
  for (final track in tracks) {
    for (final k in track.keyframes) {
      for (final d in const [-1, 0, 1]) {
        final o = k.offsetUs + d;
        if (o >= from && o <= to) set.add(o);
      }
    }
  }
  return set.toList()..sort();
}

double _raw(KeyframeTrack t, int at) =>
    (t.enabled ? t : t.copyWith(enabled: true)).evaluateAt(at, fallbackValue: 0);

/// max |a(t + shift) - b(t)| over t in [from, to].
double _maxDiff(KeyframeTrack a, KeyframeTrack b,
    {required int from, required int to, int shift = 0}) {
  var worst = 0.0;
  for (final t in _samples([a, b], from, to)) {
    final d = (_raw(a, t + shift) - _raw(b, t)).abs();
    if (d > worst) worst = d;
  }
  return worst;
}

void _expectValidHandles(KeyframeTrack t) {
  for (final k in t.keyframes) {
    for (final h in [k.outTangent, k.inTangent]) {
      if (h == null) continue;
      expect(h.x, inInclusiveRange(0.0, 1.0), reason: '${k.id} handle x');
      expect(h.y.isFinite, isTrue);
    }
  }
  for (var i = 1; i < t.keyframes.length; i++) {
    expect(t.keyframes[i].offsetUs, greaterThan(t.keyframes[i - 1].offsetUs));
  }
}

Future<ProviderContainer> _createContainer(Directory dir) async {
  final cache = SqliteCacheService();
  await cache.init(overrideDirectory: dir.path);
  final engine = EngineController(initialWidth: 320, initialHeight: 180);
  return ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
      engineControllerProvider.overrideWithValue(engine),
    ],
  );
}

Future<(ProviderContainer, ProjectNotifier, Directory)> _openProject(
    String name) async {
  final tmp = await Directory.systemTemp.createTemp('vexumi_s962_');
  final container = await _createContainer(tmp);
  addTearDown(() {
    final c = container.read(sqliteCacheProvider);
    final e = container.read(engineControllerProvider);
    container.dispose();
    e.dispose();
    c.dispose();
    try {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    } catch (_) {}
  });
  final proj = container.read(projectProvider.notifier);
  await proj.createAndOpenProject(name: name);
  return (container, proj, tmp);
}

/// Bezier/ease/hold track used by notifier tests (clip-local offsets).
KeyframeTrack _editTrack() => KeyframeTrack.normalized(keyframes: const [
      KeyframePoint(
        id: 'a',
        offsetUs: 0,
        value: 0.1,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: KeyframeTangent(0.7, 0.6),
        tangentMode: KeyframeTangentMode.aligned,
      ),
      KeyframePoint(
        id: 'b',
        offsetUs: 1000000,
        value: 0.9,
        interpolation: KeyframeInterpolation.easeInOut,
        inTangent: KeyframeTangent(0.6, 0.2),
        tangentMode: KeyframeTangentMode.aligned,
      ),
      KeyframePoint(
        id: 'c',
        offsetUs: 2000000,
        value: -0.4,
        interpolation: KeyframeInterpolation.bezier,
        outTangent: KeyframeTangent(0.95, -0.5),
      ),
      KeyframePoint(
        id: 'd',
        offsetUs: 3000000,
        value: 0.5,
        interpolation: KeyframeInterpolation.hold,
        inTangent: KeyframeTangent(0.95, 0.3),
      ),
      KeyframePoint(id: 'e', offsetUs: 3600000, value: 0.0),
    ]);

TimelineClip _clipWith(KeyframeTrack posX) => TimelineClip(
      id: 'c1',
      trackId: 'v1',
      kind: ClipKind.video,
      name: 'Clip 1',
      assetId: 'asset-1',
      timelineStartUs: 1000000,
      durationUs: 4000000,
      sourceInUs: 0,
      maxSourceDurationUs: 20000000,
      transform: ClipTransform(posXTrack: posX, rotationTrack: posX),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Stage 9.6.2 — curve-preserving insert (de Casteljau)', () {
    test('insert at random offsets keeps random curves (≤1e-9)', () {
      final r = _Lcg(9620001);
      var inserts = 0;
      for (var n = 0; n < 40; n++) {
        final track = _randomTrack(r);
        final first = track.keyframes.first.offsetUs;
        final last = track.keyframes.last.offsetUs;
        for (var j = 0; j < 12; j++) {
          final raw = first - 50000 + r.nextInt(last - first + 100000);
          final at = raw < 0 ? 0 : raw;
          final next = track.insertPreservingCurve(raw, id: 'new');
          if (track.keyframes.any((k) => k.offsetUs == at)) {
            expect(next, same(track));
            continue;
          }
          expect(next.keyframes.any((k) => k.id == 'new' && k.offsetUs == at),
              isTrue);
          _expectValidHandles(next);
          final diff = _maxDiff(next, track, from: 0, to: last + 100000);
          expect(diff, lessThanOrEqualTo(_tol),
              reason: 'track $n insert @$at: $diff');
          inserts++;
        }
      }
      expect(inserts, greaterThan(400));
    });

    test('bezier insert splits exactly; hold/linear stay plain; modes settle',
        () {
      final track = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(
          id: 'a',
          offsetUs: 0,
          value: 0,
          interpolation: KeyframeInterpolation.bezier,
          outTangent: KeyframeTangent(0.25, 1.2),
          inTangent: KeyframeTangent(0.3, 0.0),
          tangentMode: KeyframeTangentMode.auto,
        ),
        KeyframePoint(
          id: 'b',
          offsetUs: 900000,
          value: 1,
          interpolation: KeyframeInterpolation.linear,
          inTangent: KeyframeTangent(0.4, -0.3),
        ),
        KeyframePoint(id: 'c', offsetUs: 1800000, value: 3),
      ]);
      final split = track.insertPreservingCurve(300000, id: 'n');
      expect(split.keyframes.map((k) => k.id), ['a', 'n', 'b', 'c']);
      final n = split.keyframes[1];
      expect(n.interpolation, KeyframeInterpolation.bezier);
      expect(n.tangentMode, KeyframeTangentMode.aligned);
      expect(n.inTangent, isNotNull);
      expect(n.outTangent, isNotNull);
      // The out handle of `a` keeps its direction (de Casteljau), so `a`
      // stays smooth; `auto` is frozen to `aligned` to keep the shape.
      final a = split.keyframes[0];
      expect(a.outTangent!.y / (a.outTangent!.x * 300000),
          closeTo(1.2 / (0.25 * 900000), 1e-15));
      expect(a.tangentMode, KeyframeTangentMode.aligned);
      expect(_maxDiff(split, track, from: 0, to: 1800000),
          lessThanOrEqualTo(_tol));

      final linear = track.insertPreservingCurve(1200000, id: 'm');
      final m = linear.keyframes.firstWhere((k) => k.id == 'm');
      expect(m.interpolation, KeyframeInterpolation.linear);
      expect(m.outTangent, isNull);
      expect(m.inTangent, isNull);
      expect(m.tangentMode, isNull);
      expect(_maxDiff(linear, track, from: 0, to: 1800000),
          lessThanOrEqualTo(_tol));
    });

    test('auxiliary key where an exact piece needs time handles beyond [0,1]',
        () {
      // x1 = inX = 0.95: x(s) is S-shaped; the piece [0, 0.8] of the segment
      // needs out.x = 2.85·0.8/(3·x(0.8)) > 1, so a key at x(0.5) is added.
      final track = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(
          id: 'a',
          offsetUs: 0,
          value: 0,
          interpolation: KeyframeInterpolation.bezier,
          outTangent: KeyframeTangent(0.95, 0.4),
        ),
        KeyframePoint(
          id: 'b',
          offsetUs: 1000000,
          value: 1,
          inTangent: KeyframeTangent(0.95, -0.4),
        ),
      ]);
      // x(0.8) = 0.6224
      final split = track.insertPreservingCurve(622400, id: 'n');
      expect(split.keyframes.map((k) => k.id), ['a', 'a_aux500000', 'n', 'b']);
      expect(split.keyframes[1].tangentMode, KeyframeTangentMode.aligned);
      _expectValidHandles(split);
      expect(_maxDiff(split, track, from: 0, to: 1000000),
          lessThanOrEqualTo(_tol));
      // Symmetric segment: a cut before the slow point needs the auxiliary
      // key in the right piece; a cut at the slow point needs none.
      final early = track.insertPreservingCurve(300000, id: 'n');
      expect(early.keyframes.map((k) => k.id), ['a', 'n', 'a_aux500000', 'b']);
      expect(_maxDiff(early, track, from: 0, to: 1000000),
          lessThanOrEqualTo(_tol));
      final mid = track.insertPreservingCurve(500000, id: 'n');
      expect(mid.keyframes.map((k) => k.id), ['a', 'n', 'b']);
      _expectValidHandles(mid);
      expect(_maxDiff(mid, track, from: 0, to: 1000000),
          lessThanOrEqualTo(_tol));
    });

    test('before the first / after the last key the curve stays constant', () {
      final track = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(id: 'a', offsetUs: 200000, value: 2),
        KeyframePoint(
          id: 'b',
          offsetUs: 600000,
          value: 5,
          interpolation: KeyframeInterpolation.bezier,
          outTangent: KeyframeTangent(0.5, 3.0),
        ),
      ]);
      final before = track.insertPreservingCurve(50000, id: 'x');
      final after = track.insertPreservingCurve(900000, id: 'y');
      expect(before.keyframes.first.id, 'x');
      expect(after.keyframes.last.id, 'y');
      expect(_maxDiff(before, track, from: 0, to: 1200000),
          lessThanOrEqualTo(_tol));
      expect(_maxDiff(after, track, from: 0, to: 1200000),
          lessThanOrEqualTo(_tol));
    });
  });

  group('Stage 9.6.2 — trim / split keep the curve (ease → exact Bezier)', () {
    test('random split points: both halves match the source (≤1e-9)', () {
      final r = _Lcg(9620002);
      var splits = 0;
      for (var n = 0; n < 60; n++) {
        final track = _randomTrack(r, enabled: n % 7 != 0);
        final total = track.keyframes.last.offsetUs + 80000;
        for (var j = 0; j < 6; j++) {
          final at = 1 + r.nextInt(total - 2);
          final left = track.trimToRange(
              startDeltaUs: 0, newDurationUs: at, fallbackValue: 0.5);
          final right = track.trimToRange(
              startDeltaUs: at, newDurationUs: total - at, fallbackValue: 0.5);
          _expectValidHandles(left);
          _expectValidHandles(right);
          expect(left.enabled, track.enabled);
          expect(_maxDiff(left, track, from: 0, to: at),
              lessThanOrEqualTo(_tol),
              reason: 'track $n left of $at');
          expect(_maxDiff(track, right, from: 0, to: total - at, shift: at),
              lessThanOrEqualTo(_tol),
              reason: 'track $n right of $at');
          splits++;
        }
      }
      expect(splits, 360);
    });

    test('random head+tail trims (same and different segments)', () {
      final r = _Lcg(9620003);
      for (var n = 0; n < 60; n++) {
        final track = _randomTrack(r, keys: 4 + n % 4);
        final total = track.keyframes.last.offsetUs + 50000;
        for (var j = 0; j < 6; j++) {
          final start = r.nextInt(total - 50000);
          final dur = 40000 + r.nextInt(total - start - 40000);
          final trimmed = track.trimToRange(
              startDeltaUs: start, newDurationUs: dur, fallbackValue: 0);
          _expectValidHandles(trimmed);
          expect(trimmed.keyframes.first.offsetUs, greaterThanOrEqualTo(0));
          expect(trimmed.keyframes.last.offsetUs, lessThanOrEqualTo(dur));
          expect(_maxDiff(track, trimmed, from: 0, to: dur, shift: start),
              lessThanOrEqualTo(_tol),
              reason: 'track $n trim [$start, +$dur]');
        }
      }
    });

    test('ease segments become exact Bezier; hold/linear keep their type', () {
      for (final ease in const [
        KeyframeInterpolation.easeIn,
        KeyframeInterpolation.easeOut,
        KeyframeInterpolation.easeInOut,
      ]) {
        final track = KeyframeTrack.normalized(keyframes: [
          KeyframePoint(id: 'a', offsetUs: 0, value: -1, interpolation: ease),
          KeyframePoint(
              id: 'b', offsetUs: 1000000, value: 2, interpolation: ease),
          const KeyframePoint(id: 'c', offsetUs: 2000000, value: 0.5),
        ]);
        final t = track.trimToRange(
            startDeltaUs: 250000, newDurationUs: 1500000, fallbackValue: 0);
        expect(t.keyframes.map((k) => k.id), ['a_head', 'b', 'c_tail']);
        expect(t.keyframes[0].interpolation, KeyframeInterpolation.bezier);
        expect(t.keyframes[1].interpolation, KeyframeInterpolation.bezier);
        // Converted presets keep linear time handles (evaluator fast path).
        expect(t.keyframes[0].outTangent!.x, KeyframeCurveMath.oneThird);
        expect(t.keyframes[1].inTangent!.x, KeyframeCurveMath.oneThird);
        expect(t.keyframes[2].interpolation, KeyframeInterpolation.linear);
        expect(_maxDiff(track, t, from: 0, to: 1500000, shift: 250000),
            lessThanOrEqualTo(_tol));
      }

      final legacy = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(
            id: 'a',
            offsetUs: 0,
            value: 0,
            interpolation: KeyframeInterpolation.hold),
        KeyframePoint(id: 'b', offsetUs: 500000, value: 1),
        KeyframePoint(id: 'c', offsetUs: 1500000, value: 3),
      ]);
      final t = legacy.trimToRange(
          startDeltaUs: 200000, newDurationUs: 1000000, fallbackValue: 0);
      expect(t.keyframes.map((k) => (k.id, k.offsetUs, k.interpolation)), [
        ('a_head', 0, KeyframeInterpolation.hold),
        ('b', 300000, KeyframeInterpolation.linear),
        ('c_tail', 1000000, KeyframeInterpolation.linear),
      ]);
      expect(t.keyframes[2].value, closeTo(2.4, 1e-12));
      expect(jsonEncode(t.toJson()), isNot(contains('Tangent')));
      expect(jsonEncode(t.toJson()), isNot(contains('tangentMode')));
    });

    test('auto keys next to a cut are frozen so later edits keep the shape',
        () {
      final track = KeyframeTrack.normalized(keyframes: [
        for (final (i, v) in const [0.0, 1.0, 3.0, 2.0, 4.0].indexed)
          KeyframePoint(
            id: 'k$i',
            offsetUs: i * 300000,
            value: v,
            interpolation: KeyframeInterpolation.bezier,
            tangentMode: KeyframeTangentMode.auto,
          ),
      ]).recomputeAutoTangents();
      final t = track.trimToRange(
          startDeltaUs: 450000, newDurationUs: 600000, fallbackValue: 0);
      expect(_maxDiff(track, t, from: 0, to: 600000, shift: 450000),
          lessThanOrEqualTo(_tol));
      // A later recomputation (any edit) must not move the trimmed curve.
      final again = t.recomputeAutoTangents();
      expect(_maxDiff(track, again, from: 0, to: 600000, shift: 450000),
          lessThanOrEqualTo(_tol));
      for (final k in t.keyframes) {
        expect(k.tangentMode, isNot(KeyframeTangentMode.auto),
            reason: '${k.id} lost a neighbour or got new handles');
      }
    });
  });

  group('Stage 9.6.2 — auto tangents, aligned/free, preset → Bezier', () {
    test('auto: explicit handles, flat ends/extrema, no overshoot', () {
      const values = [0.0, 1.0, 3.0, 2.0, 2.0, 5.0, 6.0];
      const offsets = [0, 100000, 450000, 600000, 900000, 1000000, 1600000];
      final track = KeyframeTrack.normalized(keyframes: [
        for (var i = 0; i < values.length; i++)
          KeyframePoint(
            id: 'k$i',
            offsetUs: offsets[i],
            value: values[i],
            interpolation: KeyframeInterpolation.bezier,
            tangentMode: KeyframeTangentMode.auto,
          ),
      ]);
      final auto = track.recomputeAutoTangents();
      final ks = auto.keyframes;
      expect(ks.first.inTangent, isNull);
      expect(ks.first.outTangent!.y, 0.0);
      expect(ks.last.outTangent, isNull);
      expect(ks.last.inTangent!.y, 0.0);
      expect(ks[2].outTangent!.y, 0.0, reason: 'local maximum is flat');
      expect(ks[3].inTangent!.y, 0.0, reason: 'flat neighbour secant');
      for (var i = 0; i < ks.length; i++) {
        final k = ks[i];
        if (k.outTangent != null) expect(k.outTangent!.x, 1 / 3);
        if (k.inTangent != null) expect(k.inTangent!.x, 1 / 3);
        if (k.inTangent != null && k.outTangent != null) {
          // Same slope on both sides (smooth).
          final hp = (offsets[i] - offsets[i - 1]).toDouble();
          final hn = (offsets[i + 1] - offsets[i]).toDouble();
          expect(-k.inTangent!.y / hp, closeTo(k.outTangent!.y / hn, 1e-18));
        }
      }
      // Every segment stays inside its end values and is monotone.
      for (var i = 0; i + 1 < ks.length; i++) {
        final lo = values[i] < values[i + 1] ? values[i] : values[i + 1];
        final hi = values[i] < values[i + 1] ? values[i + 1] : values[i];
        double? prev;
        for (var t = offsets[i]; t <= offsets[i + 1]; t += 1000) {
          final v = auto.evaluateAt(t, fallbackValue: 0);
          expect(v, inInclusiveRange(lo - 1e-12, hi + 1e-12));
          if (prev != null) {
            expect((v - prev) * (values[i + 1] - values[i]),
                greaterThanOrEqualTo(-1e-12));
          }
          prev = v;
        }
      }
      final json = jsonEncode(auto.toJson());
      expect('outTangent'.allMatches(json).length, ks.length - 1);
      expect('inTangent'.allMatches(json).length, ks.length - 1);
      // Idempotent and a no-op on tracks without auto keys.
      expect(auto.recomputeAutoTangents(), auto);
      final legacy = _randomTrack(_Lcg(1));
      expect(legacy.recomputeAutoTangents(), same(legacy));
    });

    test('every preset converts to Bezier without moving the curve', () {
      for (final preset in const [
        KeyframeInterpolation.linear,
        KeyframeInterpolation.easeIn,
        KeyframeInterpolation.easeOut,
        KeyframeInterpolation.easeInOut,
      ]) {
        final track = KeyframeTrack.normalized(keyframes: [
          KeyframePoint(
              id: 'a', offsetUs: 0, value: 0.3, interpolation: preset),
          const KeyframePoint(id: 'b', offsetUs: 700000, value: -1.7),
          const KeyframePoint(id: 'c', offsetUs: 900000, value: 1),
        ]);
        final bz = track.withInterpolation('a', KeyframeInterpolation.bezier);
        expect(bz.keyframes[0].interpolation, KeyframeInterpolation.bezier);
        expect(bz.keyframes[0].tangentMode, isNotNull);
        expect(_maxDiff(bz, track, from: 0, to: 900000),
            lessThanOrEqualTo(1e-12));
        // Back to the preset drops the segment's handles.
        final back = bz.withInterpolation('a', preset);
        expect(back.keyframes[0].outTangent, isNull);
        expect(back.keyframes[1].inTangent, isNull);
        expect(_maxDiff(back, track, from: 0, to: 900000), 0.0);
      }
    });

    test('aligned rotates the opposite handle; free and Alt break it', () {
      final base = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(
            id: 'a',
            offsetUs: 0,
            value: 0,
            interpolation: KeyframeInterpolation.bezier),
        KeyframePoint(
          id: 'b',
          offsetUs: 400000,
          value: 1,
          interpolation: KeyframeInterpolation.bezier,
          inTangent: KeyframeTangent(0.5, -0.2),
          outTangent: KeyframeTangent(0.25, 0.1),
          tangentMode: KeyframeTangentMode.auto,
        ),
        KeyframePoint(id: 'c', offsetUs: 1200000, value: 0),
      ]);
      // Editing an auto key makes it aligned; the in handle keeps its time
      // fraction and turns onto the out handle's line.
      final t = base.withHandles('b',
          outTangent: const KeyframeTangent(0.5, -0.6));
      final b = t.keyframes[1];
      expect(b.tangentMode, KeyframeTangentMode.aligned);
      expect(b.outTangent, const KeyframeTangent(0.5, -0.6));
      expect(b.inTangent!.x, 0.5);
      final slopeOut = -0.6 / (0.5 * 800000);
      expect(-b.inTangent!.y / (0.5 * 400000), closeTo(slopeOut, 1e-18));
      // x is clamped into [0, 1].
      final clamped = t.withHandles('b',
          inTangent: const KeyframeTangent(1.7, 0.3), breakAlignment: true);
      expect(clamped.keyframes[1].inTangent, const KeyframeTangent(1.0, 0.3));
      expect(clamped.keyframes[1].tangentMode, KeyframeTangentMode.free);
      expect(clamped.keyframes[1].outTangent, b.outTangent);
      // Free: the other handle is untouched.
      final free = t
          .withTangentMode('b', KeyframeTangentMode.free)
          .withHandles('b', outTangent: const KeyframeTangent(0.1, 2.0));
      expect(free.keyframes[1].inTangent, b.inTangent);
      // Switching to aligned turns the in handle onto the out handle's line.
      final aligned = free.withTangentMode('b', KeyframeTangentMode.aligned);
      final ab = aligned.keyframes[1];
      expect(-ab.inTangent!.y / (ab.inTangent!.x * 400000),
          closeTo(2.0 / (0.1 * 800000), 1e-15));
      // Auto rewrites the handles from the neighbours.
      final auto = aligned.withTangentMode('b', KeyframeTangentMode.auto);
      expect(auto.keyframes[1].outTangent!.y, 0.0, reason: 'local maximum');
    });

    test('dragging a handle of a preset segment converts it exactly first',
        () {
      final track = KeyframeTrack.normalized(keyframes: const [
        KeyframePoint(
            id: 'a',
            offsetUs: 0,
            value: 0,
            interpolation: KeyframeInterpolation.easeIn),
        KeyframePoint(
            id: 'b',
            offsetUs: 500000,
            value: 1,
            interpolation: KeyframeInterpolation.easeOut),
        KeyframePoint(id: 'c', offsetUs: 1000000, value: 3),
      ]);
      // Editing only the out handle of `b` must not move segment a→b.
      final t = track.withHandles('b',
          outTangent: const KeyframeTangent(0.2, 1.0), breakAlignment: true);
      expect(t.keyframes[0].interpolation, KeyframeInterpolation.easeIn);
      expect(t.keyframes[1].interpolation, KeyframeInterpolation.bezier);
      expect(_maxDiff(t, track, from: 0, to: 500000), lessThanOrEqualTo(_tol));
    });

    test('moving a key keeps order and recomputes auto neighbours', () {
      final track = KeyframeTrack.normalized(keyframes: [
        for (var i = 0; i < 4; i++)
          KeyframePoint(
            id: 'k$i',
            offsetUs: i * 100000,
            value: i * i * 1.0,
            interpolation: KeyframeInterpolation.bezier,
            tangentMode: KeyframeTangentMode.auto,
          ),
      ]).recomputeAutoTangents();
      final moved = track.withMovedKey('k1', offsetUs: 500000, value: 7);
      expect(moved.keyframes.map((k) => k.offsetUs), [0, 199999, 200000, 300000]);
      expect(moved.keyframes[1].value, 7);
      expect(moved, moved.recomputeAutoTangents());
      expect(moved.keyframes[2].outTangent,
          isNot(track.keyframes[2].outTangent));
      expect(track.withMovedKey('k0', offsetUs: -5).keyframes.first.offsetUs, 0);
    });
  });

  group('Stage 9.6.2 — ProjectNotifier operations and Undo/Redo', () {
    test(
        'insert, interpolation, handles, mode, move: one Undo step each; '
        'locked track is read-only', () async {
      final (container, proj, _) = await _openProject('S962 ops');
      proj.applyEditorCommand(AddClipCommand(_clipWith(_editTrack())));
      TimelineClip clip() =>
          container.read(projectProvider).project.clipById('c1')!;
      KeyframeTrack posX() => clip().transform.posXTrack;

      // Inspector-style insert inside the bezier segment a→b (playhead).
      final before = posX();
      container.read(playbackProvider.notifier).seekUs(1000000 + 400000);
      expect(proj.toggleKeyframeAtPlayhead('c1', TransformParam.posX), isTrue);
      expect(posX().keyframes.length, before.keyframes.length + 1);
      expect(_maxDiff(posX(), before, from: 0, to: 4000000),
          lessThanOrEqualTo(_tol));
      final inserted = posX();
      proj.undo();
      expect(posX(), before);
      proj.redo();
      expect(posX(), inserted);

      // Value edit of a bezier key keeps its handles.
      final valued = proj.applyTransformValueAtPlayhead(
          clip(), TransformParam.posX, 0.25);
      proj.updateClip(valued);
      final edited = posX().keyframes.firstWhere((k) => k.offsetUs == 400000);
      expect(edited.value, 0.25);
      expect(edited.inTangent, isNotNull);
      expect(edited.outTangent, isNotNull);
      proj.undo();

      // Preset (ease_in_out on b) → Bezier: no jump, one Undo step.
      final pre = posX();
      expect(
          proj.setKeyframeInterpolation(
              'c1', TransformParam.posX, KeyframeInterpolation.bezier,
              keyframeId: 'b'),
          isTrue);
      expect(posX().keyframes.firstWhere((k) => k.id == 'b').interpolation,
          KeyframeInterpolation.bezier);
      expect(_maxDiff(posX(), pre, from: 0, to: 4000000),
          lessThanOrEqualTo(1e-12));
      proj.undo();
      expect(posX(), pre);
      proj.redo();
      expect(_maxDiff(posX(), pre, from: 0, to: 4000000),
          lessThanOrEqualTo(1e-12));

      // Handles, tangent mode, move.
      var undoBase = posX();
      expect(
          proj.setKeyframeHandles('c1', TransformParam.posX, 'c',
              outTangent: const KeyframeTangent(0.3, 0.9)),
          isTrue);
      expect(posX().keyframes.firstWhere((k) => k.id == 'c').outTangent,
          const KeyframeTangent(0.3, 0.9));
      proj.undo();
      expect(posX(), undoBase);
      expect(
          proj.setKeyframeTangentMode(
              'c1', TransformParam.posX, 'c', KeyframeTangentMode.auto),
          isTrue);
      final c = posX().keyframes.firstWhere((k) => k.id == 'c');
      expect(c.tangentMode, KeyframeTangentMode.auto);
      expect(c.outTangent!.x, 1 / 3);
      proj.undo();
      expect(posX(), undoBase);
      expect(
          proj.moveKeyframe('c1', TransformParam.posX, 'c',
              offsetUs: 2100017, value: 0.0),
          isTrue);
      final moved = posX().keyframes.firstWhere((k) => k.id == 'c');
      // Snapped to the project frame grid.
      expect(moved.offsetUs,
          container.read(projectProvider).project.fps.snapToFrameUs(2100017));
      expect(moved.value, 0.0);
      proj.undo();
      expect(posX(), undoBase);
      expect(proj.moveKeyframe('c1', TransformParam.posX, 'missing'), isFalse);

      // Locked track: nothing changes, no history entry.
      undoBase = posX();
      proj.toggleTrackLock('v1');
      expect(container.read(projectProvider).project.tracks
          .firstWhere((t) => t.id == 'v1').locked, isTrue);
      final lockedClip = clip();
      expect(
          proj.setKeyframeInterpolation(
              'c1', TransformParam.posX, KeyframeInterpolation.bezier,
              keyframeId: 'b'),
          isFalse);
      expect(
          proj.setKeyframeHandles('c1', TransformParam.posX, 'c',
              outTangent: const KeyframeTangent(0.3, 0.9)),
          isFalse);
      expect(
          proj.setKeyframeTangentMode(
              'c1', TransformParam.posX, 'c', KeyframeTangentMode.free),
          isFalse);
      expect(proj.moveKeyframe('c1', TransformParam.posX, 'c', value: 3),
          isFalse);
      expect(proj.beginKeyframeGesture('c1'), isFalse);
      expect(clip(), lockedClip);
      proj.undo(); // unlocks (the lock was the last command)
      expect(container.read(projectProvider).project.tracks
          .firstWhere((t) => t.id == 'v1').locked, isFalse);
      expect(posX(), undoBase);
    });

    test('gesture: many updates = one Undo step, coalesced sync, Esc rollback',
        () async {
      final (container, proj, _) = await _openProject('S962 gesture');
      proj.applyEditorCommand(AddClipCommand(_clipWith(_editTrack())));
      TimelineClip clip() =>
          container.read(projectProvider).project.clipById('c1')!;
      final scheduler = SchedulerBinding.instance;
      final start = clip();

      expect(proj.beginKeyframeGesture('c1'), isTrue);
      expect(proj.isKeyframeGestureActive, isTrue);
      final callbacksBefore = scheduler.transientCallbackCount;
      for (var i = 1; i <= 20; i++) {
        proj.updateKeyframeGesture(proj.withKeyframeHandles(
          clip(),
          TransformParam.posX,
          'a',
          outTangent: KeyframeTangent(0.7, 0.6 + i * 0.05),
        )!);
      }
      // 20 updates schedule a single engine sync for the next frame.
      expect(scheduler.transientCallbackCount, callbacksBefore + 1);
      expect(clip().transform.posXTrack.keyframes.first.outTangent,
          const KeyframeTangent(0.7, 1.6));
      expect(proj.commitKeyframeGesture(description: 'Drag handle'), isTrue);
      expect(scheduler.transientCallbackCount, callbacksBefore);
      expect(proj.isKeyframeGestureActive, isFalse);
      final end = clip();
      proj.undo();
      expect(clip(), start, reason: 'one Undo step reverts the whole gesture');
      proj.redo();
      expect(clip(), end);

      // Esc: state restored, history untouched (Undo reverts the gesture
      // committed above, not the cancelled one).
      expect(proj.beginKeyframeGesture('c1'), isTrue);
      for (var i = 0; i < 5; i++) {
        proj.updateKeyframeGesture(proj.withKeyframeMoved(
            clip(), TransformParam.posX, 'b',
            offsetUs: 1200000 + i * 40000, value: 2.0)!);
      }
      expect(clip(), isNot(end));
      proj.cancelKeyframeGesture();
      expect(scheduler.transientCallbackCount, callbacksBefore);
      expect(clip(), end);
      proj.undo();
      expect(clip(), start);

      // An unchanged gesture adds no history entry.
      proj.redo();
      expect(proj.beginKeyframeGesture('c1'), isTrue);
      expect(proj.commitKeyframeGesture(), isFalse);
      proj.undo();
      expect(clip(), start);
    });

    test('split and trim through the notifier keep source-frame values; '
        'Undo/Redo', () async {
      final (container, proj, _) = await _openProject('S962 split/trim');
      proj.applyEditorCommand(AddClipCommand(_clipWith(_editTrack())));
      final original = container.read(projectProvider).project.clipById('c1')!;
      final src = original.transform.posXTrack;

      // Split at clip-local 1.4 s (inside the ease_in_out segment b→c) and
      // at 0.7 s of the 0.95-handle bezier segment c→d is checked by trim.
      container.read(playbackProvider.notifier).seekUs(1000000 + 1400000);
      proj.splitClipAtPlayhead(clipId: 'c1');
      final clips = container.read(projectProvider).project.clips;
      expect(clips.length, 2);
      final left = clips.firstWhere((c) => c.id == 'c1');
      final right = clips.firstWhere((c) => c.id != 'c1');
      final cut = left.durationUs;
      for (final c in [left, right]) {
        _expectValidHandles(c.transform.posXTrack);
        _expectValidHandles(c.transform.rotationTrack);
      }
      expect(
          _maxDiff(left.transform.posXTrack, src, from: 0, to: cut),
          lessThanOrEqualTo(_tol));
      expect(
          _maxDiff(src, right.transform.posXTrack,
              from: 0, to: right.durationUs, shift: cut),
          lessThanOrEqualTo(_tol));
      expect(right.transform.posXTrack.keyframes.first.interpolation,
          KeyframeInterpolation.bezier,
          reason: 'ease_in_out piece is now an exact Bezier');
      String clipsJson() => jsonEncode(
          [for (final c in container.read(projectProvider).project.clips) c]);
      final splitState = clipsJson();
      proj.undo();
      expect(clipsJson(), jsonEncode([original]));
      proj.redo();
      expect(clipsJson(), splitState);
      proj.undo();

      // Tail trim to 2.7 s: cuts c→d at t = 0.7 (around s ≈ 0.86), so the
      // remaining piece contains the slow point and gets an auxiliary key.
      proj.trimClip('c1',
          newStartUs: original.timelineStartUs,
          newDurationUs: 2700000,
          newSourceInUs: original.sourceInUs,
          isHeadTrim: false);
      final tail = container.read(projectProvider).project.clipById('c1')!;
      final tt = tail.transform.posXTrack;
      _expectValidHandles(tt);
      expect(tt.keyframes.map((k) => k.id), contains(startsWith('c_aux')));
      expect(_maxDiff(tt, src, from: 0, to: 2700000), lessThanOrEqualTo(_tol));
      // Head trim by 0.3 s inside the bezier segment a→b.
      proj.trimClip('c1',
          newStartUs: original.timelineStartUs + 300000,
          newDurationUs: 2400000,
          newSourceInUs: original.sourceInUs + 300000,
          isHeadTrim: true);
      final both = container.read(projectProvider).project.clipById('c1')!;
      expect(
          _maxDiff(src, both.transform.posXTrack,
              from: 0, to: 2400000, shift: 300000),
          lessThanOrEqualTo(_tol));
      proj.undo();
      proj.undo();
      expect(jsonEncode(container.read(projectProvider).project.clipById('c1')),
          jsonEncode(original));
    });

    test('edited curves survive save / reopen; legacy JSON is unchanged',
        () async {
      final (container, proj, tmp) = await _openProject('S962 persist');
      final edited = _editTrack()
          .insertPreservingCurve(500000, id: 'ins')
          .withTangentMode('c', KeyframeTangentMode.auto)
          .trimToRange(
              startDeltaUs: 100000, newDurationUs: 2600000, fallbackValue: 0);
      proj.applyEditorCommand(AddClipCommand(_clipWith(edited)));
      final roundTrip = KeyframeTrack.fromJson(
          jsonDecode(jsonEncode(edited.toJson())) as Map<String, dynamic>);
      expect(roundTrip, edited);
      expect(_maxDiff(roundTrip, edited, from: 0, to: 2600000), 0.0);

      final path = p.join(tmp.path, 's962.vxproj');
      expect(await proj.saveProject(saveAsPath: path), isTrue);
      proj.newProject(name: 'Temp');
      await proj.openProject(path);
      final reopened =
          container.read(projectProvider).project.clipById('c1')!;
      expect(reopened.transform.posXTrack, edited);
      expect(reopened.transform.rotationTrack, edited);
      expect(jsonEncode(reopened.transform.posXTrack.toJson()),
          jsonEncode(edited.toJson()));

      // A pre-9.6 project: operations that do not edit curves keep the JSON
      // byte-identical (no tangents, no modes added).
      const legacyJson = {
        'enabled': true,
        'keyframes': [
          {'id': 'a', 'offsetUs': 0, 'value': 0.0, 'interpolation': 'hold'},
          {'id': 'b', 'offsetUs': 500000, 'value': 1.0, 'interpolation': 'linear'},
          {'id': 'c', 'offsetUs': 900000, 'value': 0.5, 'interpolation': 'linear'},
        ],
      };
      final legacy = KeyframeTrack.fromJson(legacyJson);
      expect(jsonEncode(legacy.recomputeAutoTangents().toJson()),
          jsonEncode(legacyJson));
      expect(
          jsonEncode(legacy
              .withMovedKey('b', value: 1.0)
              .withInterpolation('b', KeyframeInterpolation.linear)
              .toJson()),
          jsonEncode(legacyJson));
      final legacyTrim = legacy.trimToRange(
          startDeltaUs: 0, newDurationUs: 700000, fallbackValue: 0);
      expect(jsonEncode(legacyTrim.toJson()), isNot(contains('Tangent')));
      expect(jsonEncode(legacyTrim.toJson()), isNot(contains('tangentMode')));
    });
  });
}
