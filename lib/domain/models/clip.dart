import 'package:flutter/foundation.dart';
import 'effects.dart';

enum ClipKind {
  video,
  image,
  audio,
  text;

  static ClipKind fromString(String value) => switch (value) {
        'image' => ClipKind.image,
        'audio' => ClipKind.audio,
        'text' => ClipKind.text,
        _ => ClipKind.video,
      };
}

@immutable
class TimelineClip {
  const TimelineClip({
    required this.id,
    required this.trackId,
    required this.kind,
    required this.name,
    this.assetId,
    required this.timelineStartUs,
    required this.durationUs,
    this.sourceInUs = 0,
    this.maxSourceDurationUs = 3600000000,
    this.speed = 1.0,
    this.volume = 1.0,
    this.videoOnly = false,
    this.fadeInUs = 0,
    this.fadeOutUs = 0,
    this.transform = const ClipTransform(),
    this.crop = const ClipCrop(),
    this.placement,
    this.effects = const ClipEffects(),
    this.transitionIn = const ClipTransition(),
    this.transitionOut = const ClipTransition(),
    this.textData,
    this.linkedGroupId,
    this.unlinked = false,
    this.groupId,
  });

  final String id;
  final String trackId;
  final ClipKind kind;
  final String name;
  final String? assetId;
  final int timelineStartUs;
  final int durationUs;
  final int sourceInUs;
  final int maxSourceDurationUs;
  final double speed;
  final double volume;
  final bool videoOnly;
  final int fadeInUs;
  final int fadeOutUs;
  final ClipTransform transform;
  final ClipCrop crop;
  final ClipPlacement? placement;
  final ClipEffects effects;
  final ClipTransition transitionIn;
  final ClipTransition transitionOut;
  final ClipTextData? textData;
  final String? linkedGroupId;
  final bool unlinked;
  final String? groupId;

  int get timelineEndUs => timelineStartUs + durationUs;

  int get sourceOutUs => sourceInUs + (durationUs * speed).round();

  /// Virtual timeline timestamp where source `0` of this clip lies.
  /// Remains invariant for a synchronized A/V pair even after a J-cut or L-cut.
  int get syncOriginTimelineUs =>
      timelineStartUs - (sourceInUs / speed).round();

  TimelineClip copyWith({
    String? id,
    String? trackId,
    String? name,
    int? timelineStartUs,
    int? durationUs,
    int? sourceInUs,
    int? maxSourceDurationUs,
    double? speed,
    double? volume,
    bool? videoOnly,
    int? fadeInUs,
    int? fadeOutUs,
    ClipTransform? transform,
    ClipCrop? crop,
    ClipPlacement? placement,
    bool clearPlacement = false,
    ClipEffects? effects,
    ClipTransition? transitionIn,
    ClipTransition? transitionOut,
    ClipTextData? textData,
    String? linkedGroupId,
    bool clearLinkedGroupId = false,
    bool? unlinked,
    String? groupId,
    bool clearGroupId = false,
  }) {
    return TimelineClip(
      id: id ?? this.id,
      trackId: trackId ?? this.trackId,
      kind: kind,
      name: name ?? this.name,
      assetId: assetId,
      timelineStartUs: timelineStartUs ?? this.timelineStartUs,
      durationUs: durationUs ?? this.durationUs,
      sourceInUs: sourceInUs ?? this.sourceInUs,
      maxSourceDurationUs: maxSourceDurationUs ?? this.maxSourceDurationUs,
      speed: speed ?? this.speed,
      volume: volume ?? this.volume,
      videoOnly: videoOnly ?? this.videoOnly,
      fadeInUs: fadeInUs ?? this.fadeInUs,
      fadeOutUs: fadeOutUs ?? this.fadeOutUs,
      transform: transform ?? this.transform,
      crop: crop ?? this.crop,
      placement: clearPlacement ? null : (placement ?? this.placement),
      effects: effects ?? this.effects,
      transitionIn: transitionIn ?? this.transitionIn,
      transitionOut: transitionOut ?? this.transitionOut,
      textData: textData ?? this.textData,
      linkedGroupId:
          clearLinkedGroupId ? null : (linkedGroupId ?? this.linkedGroupId),
      unlinked: unlinked ?? this.unlinked,
      groupId: clearGroupId ? null : (groupId ?? this.groupId),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'trackId': trackId,
        'kind': kind.name,
        'name': name,
        'assetId': assetId,
        'timelineStartUs': timelineStartUs,
        'durationUs': durationUs,
        'sourceInUs': sourceInUs,
        'maxSourceDurationUs': maxSourceDurationUs,
        'speed': speed,
        'volume': volume,
        if (videoOnly) 'videoOnly': true,
        'fadeInUs': fadeInUs,
        'fadeOutUs': fadeOutUs,
        'transform': transform.toJson(),
        'crop': crop.toJson(),
        if (placement != null) 'placement': placement!.toJson(),
        'effects': effects.toJson(),
        'transitionIn': transitionIn.toJson(),
        'transitionOut': transitionOut.toJson(),
        if (textData != null) 'text': textData!.toJson(),
        if (linkedGroupId != null) 'linkedGroupId': linkedGroupId,
        if (unlinked) 'unlinked': true,
        if (groupId != null) 'groupId': groupId,
      };

  factory TimelineClip.fromJson(Map<String, dynamic> json) {
    final kind = ClipKind.fromString(json['kind'] as String? ?? 'video');
    return TimelineClip(
      id: json['id'] as String,
      trackId: json['trackId'] as String,
      kind: kind,
      name: json['name'] as String? ?? 'Clip',
      assetId: json['assetId'] as String?,
      timelineStartUs: (json['timelineStartUs'] as int?) ?? 0,
      durationUs: ((json['durationUs'] as int?) ?? 1000000).clamp(1, 86400000000),
      sourceInUs: (json['sourceInUs'] as int?) ?? 0,
      maxSourceDurationUs: (json['maxSourceDurationUs'] as int?) ?? 3600000000,
      speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
      volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
      videoOnly: json['videoOnly'] == true,
      fadeInUs: (json['fadeInUs'] as int?) ?? 0,
      fadeOutUs: (json['fadeOutUs'] as int?) ?? 0,
      transform: ClipTransform.fromJson(json['transform'] as Map<String, dynamic>?),
      crop: ClipCrop.fromJson(json['crop'] as Map<String, dynamic>?),
      placement: json['placement'] is Map<String, dynamic>
          ? ClipPlacement.fromJson(json['placement'] as Map<String, dynamic>)
          : null,
      effects: ClipEffects.fromJson(json['effects'] as Map<String, dynamic>?),
      transitionIn:
          ClipTransition.fromJson(json['transitionIn'] as Map<String, dynamic>?),
      transitionOut:
          ClipTransition.fromJson(json['transitionOut'] as Map<String, dynamic>?),
      textData: kind == ClipKind.text
          ? ClipTextData.fromJson(json['text'] as Map<String, dynamic>?)
          : null,
      linkedGroupId: json['linkedGroupId'] as String?,
      unlinked: (json['unlinked'] as bool?) ?? false,
      groupId: json['groupId'] as String?,
    );
  }
}
