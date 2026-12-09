import 'package:flutter/foundation.dart';

enum MediaAssetType {
  video,
  image,
  audio;

  static MediaAssetType fromString(String value) {
    return switch (value) {
      'image' => MediaAssetType.image,
      'audio' => MediaAssetType.audio,
      _ => MediaAssetType.video,
    };
  }
}

@immutable
class MediaAsset {
  const MediaAsset({
    required this.id,
    required this.name,
    required this.filePath,
    required this.type,
    required this.durationUs,
    this.width = 0,
    this.height = 0,
    this.fpsNum = 30,
    this.fpsDen = 1,
    this.hasVideo = false,
    this.hasAudio = false,
    this.audioSampleRate = 0,
    this.audioChannels = 0,
    this.thumbnailPath,
    this.proxyPath,
    this.waveformPeaks = const [],
    this.isMissing = false,
  });

  final String id;
  final String name;
  final String filePath;
  final MediaAssetType type;
  final int durationUs;
  final int width;
  final int height;
  final int fpsNum;
  final int fpsDen;
  final bool hasVideo;
  final bool hasAudio;
  final int audioSampleRate;
  final int audioChannels;
  final String? thumbnailPath;
  final String? proxyPath;
  final List<double> waveformPeaks;
  final bool isMissing;

  MediaAsset copyWith({
    String? name,
    String? filePath,
    int? durationUs,
    int? width,
    int? height,
    int? fpsNum,
    int? fpsDen,
    bool? hasVideo,
    bool? hasAudio,
    String? thumbnailPath,
    String? proxyPath,
    List<double>? waveformPeaks,
    bool? isMissing,
  }) {
    return MediaAsset(
      id: id,
      name: name ?? this.name,
      filePath: filePath ?? this.filePath,
      type: type,
      durationUs: durationUs ?? this.durationUs,
      width: width ?? this.width,
      height: height ?? this.height,
      fpsNum: fpsNum ?? this.fpsNum,
      fpsDen: fpsDen ?? this.fpsDen,
      hasVideo: hasVideo ?? this.hasVideo,
      hasAudio: hasAudio ?? this.hasAudio,
      audioSampleRate: audioSampleRate,
      audioChannels: audioChannels,
      thumbnailPath: thumbnailPath ?? this.thumbnailPath,
      proxyPath: proxyPath ?? this.proxyPath,
      waveformPeaks: waveformPeaks ?? this.waveformPeaks,
      isMissing: isMissing ?? this.isMissing,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'filePath': filePath,
        'type': type.name,
        'durationUs': durationUs,
        'width': width,
        'height': height,
        'fpsNum': fpsNum,
        'fpsDen': fpsDen,
        'hasVideo': hasVideo,
        'hasAudio': hasAudio,
        'audioSampleRate': audioSampleRate,
        'audioChannels': audioChannels,
        'thumbnailPath': thumbnailPath,
        'proxyPath': proxyPath,
        'waveformPeaks': waveformPeaks,
      };

  factory MediaAsset.fromJson(Map<String, dynamic> json) {
    return MediaAsset(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Media',
      filePath: json['filePath'] as String? ?? '',
      type: MediaAssetType.fromString(json['type'] as String? ?? 'video'),
      durationUs: (json['durationUs'] as int?) ?? 5000000,
      width: (json['width'] as int?) ?? 0,
      height: (json['height'] as int?) ?? 0,
      fpsNum: (json['fpsNum'] as int?) ?? 30,
      fpsDen: (json['fpsDen'] as int?) ?? 1,
      hasVideo: (json['hasVideo'] as bool?) ?? false,
      hasAudio: (json['hasAudio'] as bool?) ?? false,
      audioSampleRate: (json['audioSampleRate'] as int?) ?? 0,
      audioChannels: (json['audioChannels'] as int?) ?? 0,
      thumbnailPath: json['thumbnailPath'] as String?,
      proxyPath: json['proxyPath'] as String?,
      waveformPeaks: (json['waveformPeaks'] as List<dynamic>?)
              ?.map((e) => (e as num).toDouble())
              .toList() ??
          const [],
    );
  }
}
