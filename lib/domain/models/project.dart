import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../../core/time/rational_time.dart';
import 'clip.dart';
import 'media_asset.dart';
import 'track.dart';

@immutable
class TimelineMarker {
  const TimelineMarker({
    required this.id,
    required this.positionUs,
    this.label = '',
    this.colorValue = 0xFFF59E0B,
  });

  final String id;
  final int positionUs;
  final String label;
  final int colorValue;

  TimelineMarker copyWith({
    String? id,
    int? positionUs,
    String? label,
    int? colorValue,
  }) {
    return TimelineMarker(
      id: id ?? this.id,
      positionUs: positionUs ?? this.positionUs,
      label: label ?? this.label,
      colorValue: colorValue ?? this.colorValue,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'positionUs': positionUs,
        'label': label,
        'colorValue': colorValue,
      };

  factory TimelineMarker.fromJson(Map<String, dynamic> json) {
    return TimelineMarker(
      id: json['id'] as String? ?? 'marker',
      positionUs: (json['positionUs'] as int?) ?? 0,
      label: json['label'] as String? ?? '',
      colorValue: (json['colorValue'] as int?) ?? 0xFFF59E0B,
    );
  }
}

@immutable
class VideoProject {
  static const int currentSchemaVersion = 1;

  const VideoProject({
    required this.id,
    required this.name,
    this.schemaVersion = currentSchemaVersion,
    this.width = 1920,
    this.height = 1080,
    this.fps = FrameRate.fps30,
    this.assets = const [],
    this.tracks = const [],
    this.clips = const [],
    this.markers = const [],
    this.masterVolume = 1,
    this.masterMuted = false,
    this.backgroundArgb = 0xFF000000,
    this.filePath,
    this.updatedAtIso,
  });

  final String id;
  final String name;
  final int schemaVersion;
  final int width;
  final int height;
  final FrameRate fps;
  final List<MediaAsset> assets;
  final List<TimelineTrack> tracks;
  final List<TimelineClip> clips;
  final List<TimelineMarker> markers;
  final double masterVolume;
  final bool masterMuted;
  final int backgroundArgb;
  double get masterGain => masterMuted ? 0 : masterVolume;
  final String? filePath;
  final String? updatedAtIso;

  factory VideoProject.createDefault({
    required String id,
    String name = 'Untitled Project',
  }) {
    return VideoProject(
      id: id,
      name: name,
      tracks: const [
        TimelineTrack(id: 'v1', name: 'Video 1', kind: TrackKind.video, order: 0),
        TimelineTrack(id: 'v2', name: 'Overlay / Video 2', kind: TrackKind.video, order: 1),
        TimelineTrack(id: 't1', name: 'Text', kind: TrackKind.text, order: 2),
        TimelineTrack(id: 'a1', name: 'Audio 1', kind: TrackKind.audio, order: 3),
      ],
    );
  }

  double get aspectRatio => width / (height > 0 ? height : 1);

  int get totalDurationUs {
    var maxEnd = 0;
    for (final c in clips) {
      if (c.timelineEndUs > maxEnd) maxEnd = c.timelineEndUs;
    }
    return maxEnd;
  }

  MediaAsset? assetById(String? assetId) {
    if (assetId == null) return null;
    for (final a in assets) {
      if (a.id == assetId) return a;
    }
    return null;
  }

  TimelineClip? clipById(String? clipId) {
    if (clipId == null) return null;
    for (final c in clips) {
      if (c.id == clipId) return c;
    }
    return null;
  }

  VideoProject copyWith({
    String? name,
    int? width,
    int? height,
    FrameRate? fps,
    List<MediaAsset>? assets,
    List<TimelineTrack>? tracks,
    List<TimelineClip>? clips,
    List<TimelineMarker>? markers,
    double? masterVolume,
    bool? masterMuted,
    int? backgroundArgb,
    String? filePath,
    bool clearFilePath = false,
    String? updatedAtIso,
  }) {
    return VideoProject(
      id: id,
      name: name ?? this.name,
      schemaVersion: schemaVersion,
      width: width ?? this.width,
      height: height ?? this.height,
      fps: fps ?? this.fps,
      assets: assets ?? this.assets,
      tracks: tracks ?? this.tracks,
      clips: clips ?? this.clips,
      markers: markers ?? this.markers,
      masterVolume: masterVolume ?? this.masterVolume,
      masterMuted: masterMuted ?? this.masterMuted,
      backgroundArgb: backgroundArgb ?? this.backgroundArgb,
      filePath: clearFilePath ? null : (filePath ?? this.filePath),
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
    );
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'masterVolume': masterVolume,
        'masterMuted': masterMuted,
        if (backgroundArgb != 0xFF000000) 'backgroundArgb': backgroundArgb,
        'id': id,
        'name': name,
        'width': width,
        'height': height,
        'fps': fps.toJson(),
        'updatedAtIso': updatedAtIso ?? DateTime.now().toIso8601String(),
        'assets': assets.map((e) => e.toJson()).toList(),
        'tracks': tracks.map((e) => e.toJson()).toList(),
        'clips': clips.map((e) => e.toJson()).toList(),
        if (markers.isNotEmpty)
          'markers': markers.map((e) => e.toJson()).toList(),
      };

  /// Produces the compact snapshot consumed by the C++ engine for preview & export.
  String toEngineTimelineJson({
    int? overrideWidth,
    int? overrideHeight,
    FrameRate? overrideFps,
    bool useProxies = false,
  }) {
    final assetMap = <String, MediaAsset>{for (final a in assets) a.id: a};
    final outW = overrideWidth ?? width;
    final outH = overrideHeight ?? height;
    final outFps = overrideFps ?? fps;

    final engineClips = clips.map((c) {
      final asset = c.assetId != null ? assetMap[c.assetId] : null;
      final origPath = asset?.filePath ?? '';
      var srcPath = origPath;
      if (useProxies && asset?.proxyPath != null && asset!.proxyPath!.isNotEmpty) {
        srcPath = asset.proxyPath!;
      }
      final map = c.toJson();
      map['sourcePath'] = srcPath;
      map['audioSourcePath'] = origPath;
      return map;
    }).toList();

    return jsonEncode({
      'width': outW,
      'height': outH,
      'masterGain': masterGain,
      if (backgroundArgb != 0xFF000000) 'backgroundArgb': backgroundArgb,
      'fpsNum': outFps.num,
      'fpsDen': outFps.den,
      'tracks': tracks.map((t) => t.toJson()).toList(),
      'clips': engineClips,
    });
  }

  factory VideoProject.fromJson(Map<String, dynamic> json, {String? filePath}) {
    final gain = json['masterVolume'];
    final schema = (json['schemaVersion'] as int?) ?? 1;
    if (schema > currentSchemaVersion) {
      throw FormatException('Unsupported project schema version: $schema');
    }
    return VideoProject(
      id: json['id'] as String? ?? 'proj',
      name: json['name'] as String? ?? 'Untitled Project',
      schemaVersion: schema,
      masterVolume: gain is num && gain.isFinite
          ? gain.toDouble().clamp(0.0, 1.0) : 1,
      masterMuted: json['masterMuted'] == true,
      backgroundArgb: ((json['backgroundArgb'] as int?) ?? 0) | 0xFF000000,
      width: (json['width'] as int?) ?? 1920,
      height: (json['height'] as int?) ?? 1080,
      fps: json['fps'] is Map<String, dynamic>
          ? FrameRate.fromJson(json['fps'] as Map<String, dynamic>)
          : FrameRate.fps30,
      assets: (json['assets'] as List<dynamic>?)
              ?.map((e) => MediaAsset.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
      tracks: (json['tracks'] as List<dynamic>?)
              ?.map((e) => TimelineTrack.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
      clips: (json['clips'] as List<dynamic>?)
              ?.map((e) => TimelineClip.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
      markers: (json['markers'] as List<dynamic>?)
              ?.map((e) => TimelineMarker.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
      filePath: filePath,
      updatedAtIso: json['updatedAtIso'] as String?,
    );
  }
}
