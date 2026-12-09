import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import '../native/vexumi_ffi_bindings.dart';

typedef PublishJson = Map<String, dynamic>;

class PublishFileFingerprint {
  const PublishFileFingerprint(this.size, this.modifiedUs, this.sha256Hex);
  final int size;
  final int modifiedUs;
  final String sha256Hex;

  static Future<PublishFileFingerprint> read(String path) =>
      Isolate.run(() => _read(path));

  static Future<PublishFileFingerprint> _read(String path) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException('File not found', path);
    }
    final digest = await sha256.bind(file.openRead()).single;
    final after = await file.stat();
    if (after.type != stat.type ||
        after.size != stat.size ||
        after.modified != stat.modified) {
      throw FileSystemException('File changed while reading', path);
    }
    return PublishFileFingerprint(
      stat.size,
      stat.modified.microsecondsSinceEpoch,
      digest.toString(),
    );
  }

  bool matches(PublishFileFingerprint other) =>
      size == other.size &&
      modifiedUs == other.modifiedUs &&
      sha256Hex == other.sha256Hex;

  PublishJson toJson() => {
    'size': size,
    'modifiedUs': modifiedUs,
    'sha256': sha256Hex,
  };

  factory PublishFileFingerprint.fromJson(PublishJson json) =>
      PublishFileFingerprint(
        json['size'] as int,
        json['modifiedUs'] as int,
        json['sha256'] as String,
      );
}

class VerifiedPublishMedia {
  const VerifiedPublishMedia({
    required this.fingerprint,
    required this.container,
    required this.width,
    required this.height,
    required this.hasVideo,
    required this.hasAudio,
    this.videoCodec,
    this.audioCodec,
    this.fpsNum,
    this.fpsDen,
    this.sarNum,
    this.sarDen,
    this.rotation,
    this.containerDurationUs,
    this.videoDurationUs,
    this.audioDurationUs,
    this.sampleRate,
    this.channels,
  });

  final PublishFileFingerprint fingerprint;
  final String container;
  final int width;
  final int height;
  final bool hasVideo;
  final bool hasAudio;
  final String? videoCodec;
  final String? audioCodec;
  final int? fpsNum;
  final int? fpsDen;
  final int? sarNum;
  final int? sarDen;
  final double? rotation;
  final int? containerDurationUs;
  final int? videoDurationUs;
  final int? audioDurationUs;
  final int? sampleRate;
  final int? channels;

  bool get swapsAxes =>
      rotation != null && ((rotation!.abs() % 180) - 90).abs() < 0.01;
  int get displayWidth => swapsAxes ? height : width;
  int get displayHeight => swapsAxes ? width : height;
  double get frameAspect {
    final aspect = (width * (sarNum ?? 1)) / (height * (sarDen ?? 1));
    return swapsAxes ? 1 / aspect : aspect;
  }
  String get aspectRatio {
    final horizontal = width * (sarNum ?? 1);
    final vertical = height * (sarDen ?? 1);
    final divisor = horizontal.gcd(vertical);
    return swapsAxes
        ? '${vertical ~/ divisor}:${horizontal ~/ divisor}'
        : '${horizontal ~/ divisor}:${vertical ~/ divisor}';
  }

  /// The same probed media stored at another path with identical bytes.
  VerifiedPublishMedia withFingerprint(PublishFileFingerprint value) =>
      VerifiedPublishMedia(
        fingerprint: value,
        container: container,
        width: width,
        height: height,
        hasVideo: hasVideo,
        hasAudio: hasAudio,
        videoCodec: videoCodec,
        audioCodec: audioCodec,
        fpsNum: fpsNum,
        fpsDen: fpsDen,
        sarNum: sarNum,
        sarDen: sarDen,
        rotation: rotation,
        containerDurationUs: containerDurationUs,
        videoDurationUs: videoDurationUs,
        audioDurationUs: audioDurationUs,
        sampleRate: sampleRate,
        channels: channels,
      );

  Future<bool> matchesFile(String path) async {
    try {
      return fingerprint.matches(await PublishFileFingerprint.read(path));
    } on FileSystemException {
      return false;
    }
  }

  static Future<VerifiedPublishMedia> probe(
    String path,
  ) => Isolate.run(() async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) {
      throw FileSystemException('Missing or empty media file', path);
    }
    final filePath = file.absolute.path;
    final before = await PublishFileFingerprint._read(filePath);
    final bindings = VexumiFfiBindings.tryOpen();
    if (bindings == null) throw StateError('Media probe unavailable');
    final values = bindings.inspectPublishMedia(
      filePath,
      (r) => <String, dynamic>{
        'schemaVersion': 1,
        'container': VexumiFfiBindings.readFixedUtf8(r.container, 32),
        'width': r.width,
        'height': r.height,
        'hasVideo': r.hasVideo != 0,
        'hasAudio': r.hasAudio != 0,
        'videoCodec': _codec(VexumiFfiBindings.readFixedUtf8(r.videoCodec, 32)),
        'audioCodec': _codec(VexumiFfiBindings.readFixedUtf8(r.audioCodec, 32)),
        'fpsNum': _positive(r.fpsNum),
        'fpsDen': _positive(r.fpsDen),
        'sarNum': _positive(r.sarNum),
        'sarDen': _positive(r.sarDen),
        'rotation': r.hasRotation != 0 ? r.rotation : null,
        'containerDurationUs': _duration(r.containerDurationUs),
        'videoDurationUs': _duration(r.videoDurationUs),
        'audioDurationUs': _duration(r.audioDurationUs),
        'sampleRate': _positive(r.audioSampleRate),
        'channels': _positive(r.audioChannels),
      },
    );
    final fingerprint = await PublishFileFingerprint._read(filePath);
    if (!before.matches(fingerprint)) {
      throw FileSystemException('File changed during verification', path);
    }
    return VerifiedPublishMedia.fromJson({
      ...values,
      'fingerprint': fingerprint.toJson(),
    });
  });

  static int? _positive(int value) => value > 0 ? value : null;
  static int? _duration(int value) => value >= 0 ? value : null;
  static String? _codec(String value) => value.isEmpty ? null : value;

  PublishJson toJson() => {
    'schemaVersion': 1,
    'fingerprint': fingerprint.toJson(),
    'container': container,
    'width': width,
    'height': height,
    'hasVideo': hasVideo,
    'hasAudio': hasAudio,
    'videoCodec': videoCodec,
    'audioCodec': audioCodec,
    'fpsNum': fpsNum,
    'fpsDen': fpsDen,
    'sarNum': sarNum,
    'sarDen': sarDen,
    'rotation': rotation,
    'containerDurationUs': containerDurationUs,
    'videoDurationUs': videoDurationUs,
    'audioDurationUs': audioDurationUs,
    'sampleRate': sampleRate,
    'channels': channels,
  };

  factory VerifiedPublishMedia.fromJson(PublishJson json) {
    if (json['schemaVersion'] != 1) {
      throw const FormatException('Unsupported media schema');
    }
    return VerifiedPublishMedia(
      fingerprint: PublishFileFingerprint.fromJson(
        json['fingerprint'] as PublishJson,
      ),
      container: json['container'] as String,
      width: json['width'] as int,
      height: json['height'] as int,
      hasVideo: json['hasVideo'] as bool,
      hasAudio: json['hasAudio'] as bool,
      videoCodec: json['videoCodec'] as String?,
      audioCodec: json['audioCodec'] as String?,
      fpsNum: json['fpsNum'] as int?,
      fpsDen: json['fpsDen'] as int?,
      sarNum: json['sarNum'] as int?,
      sarDen: json['sarDen'] as int?,
      rotation: (json['rotation'] as num?)?.toDouble(),
      containerDurationUs: json['containerDurationUs'] as int?,
      videoDurationUs: json['videoDurationUs'] as int?,
      audioDurationUs: json['audioDurationUs'] as int?,
      sampleRate: json['sampleRate'] as int?,
      channels: json['channels'] as int?,
    );
  }

  String idempotencyKey(String destination) => sha256
      .convert(utf8.encode('${fingerprint.sha256Hex}|$destination'))
      .toString();
}
