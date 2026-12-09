import 'package:flutter/foundation.dart';

/// Rational frame rate representation avoiding floating-point accumulation drift.
@immutable
class FrameRate {
  const FrameRate(this.num, this.den)
      : assert(num > 0),
        assert(den > 0);

  final int num;
  final int den;

  static const fps24 = FrameRate(24, 1);
  static const fps23976 = FrameRate(24000, 1001);
  static const fps25 = FrameRate(25, 1);
  static const fps2997 = FrameRate(30000, 1001);
  static const fps30 = FrameRate(30, 1);
  static const fps50 = FrameRate(50, 1);
  static const fps5994 = FrameRate(60000, 1001);
  static const fps60 = FrameRate(60, 1);
  static const fps120 = FrameRate(120, 1);

  /// Supported preset frame rates, sorted numerically (ascending). Fractional
  /// NTSC rates keep their exact rational representation.
  static const presets = <FrameRate>[
    fps23976,
    fps24,
    fps25,
    fps2997,
    fps30,
    fps50,
    fps5994,
    fps60,
    fps120,
  ];

  double get value => num / den;

  int get frameDurationUs => (1000000 * den) ~/ num;

  /// Converts a frame index to exact microseconds (integer rounded).
  int frameToUs(int frameIndex) {
    if (frameIndex <= 0) return 0;
    return (frameIndex * den * 1000000 + (num ~/ 2)) ~/ num;
  }

  /// Converts microseconds to the nearest frame index.
  int usToFrame(int timeUs) {
    if (timeUs <= 0) return 0;
    return (timeUs * num + (den * 500000)) ~/ (den * 1000000);
  }

  /// Snaps any microsecond timestamp to an exact frame boundary.
  int snapToFrameUs(int timeUs) => frameToUs(usToFrame(timeUs));

  String get label {
    if (den == 1) return '$num fps';
    // Show up to three decimals without losing the characteristic NTSC values
    // (23.976, 29.97, 59.94). The exact num/den pair is still used for all
    // timecode and frame calculations.
    final raw = value.toStringAsFixed(3);
    final trimmed = raw
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
    return '$trimmed fps';
  }

  Map<String, dynamic> toJson() => {'num': num, 'den': den};

  factory FrameRate.fromJson(Map<String, dynamic> json) {
    final n = (json['num'] as int?) ?? 30;
    final d = (json['den'] as int?) ?? 1;
    return FrameRate(n > 0 ? n : 30, d > 0 ? d : 1);
  }

  @override
  bool operator ==(Object other) =>
      other is FrameRate && other.num == num && other.den == den;

  @override
  int get hashCode => Object.hash(num, den);
}

/// Formats integer microseconds into NLE timecode HH:MM:SS:FF.
String formatTimecode(int timeUs, FrameRate fps) {
  final clamped = timeUs < 0 ? 0 : timeUs;
  final totalFrames = fps.usToFrame(clamped);
  final nominalFps = fps.value.round().clamp(1, 240);
  final ff = totalFrames % nominalFps;
  final totalSec = totalFrames ~/ nominalFps;
  final ss = totalSec % 60;
  final totalMin = totalSec ~/ 60;
  final mm = totalMin % 60;
  final hh = totalMin ~/ 60;

  String p2(int v) => v.toString().padLeft(2, '0');
  return '${p2(hh)}:${p2(mm)}:${p2(ss)}:${p2(ff)}';
}

/// Formats short ruler/clip duration labels (e.g., 01:23.4 or 12.5s).
String formatShortDuration(int timeUs) {
  final clamped = timeUs < 0 ? 0 : timeUs;
  final totalMs = clamped ~/ 1000;
  final sec = (totalMs ~/ 1000) % 60;
  final min = (totalMs ~/ 60000) % 60;
  final hr = totalMs ~/ 3600000;
  final tenths = (totalMs % 1000) ~/ 100;
  String p2(int v) => v.toString().padLeft(2, '0');
  if (hr > 0) return '$hr:${p2(min)}:${p2(sec)}';
  if (min > 0) return '${p2(min)}:${p2(sec)}.$tenths';
  return '$sec.${tenths}s';
}
