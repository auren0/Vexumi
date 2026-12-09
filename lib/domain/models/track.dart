import 'package:flutter/foundation.dart';

enum TrackKind {
  video,
  audio,
  text;

  static TrackKind fromString(String value) => switch (value) {
        'audio' => TrackKind.audio,
        'text' => TrackKind.text,
        _ => TrackKind.video,
      };
}

@immutable
class TimelineTrack {
  const TimelineTrack({
    required this.id,
    required this.name,
    required this.kind,
    required this.order,
    this.muted = false,
    this.hidden = false,
    this.locked = false,
    this.volume = 1.0,
  });

  final String id;
  final String name;
  final TrackKind kind;
  final int order;
  final bool muted;
  final bool hidden;
  final bool locked;
  final double volume;

  TimelineTrack copyWith({
    String? name,
    int? order,
    bool? muted,
    bool? hidden,
    bool? locked,
    double? volume,
  }) {
    return TimelineTrack(
      id: id,
      name: name ?? this.name,
      kind: kind,
      order: order ?? this.order,
      muted: muted ?? this.muted,
      hidden: hidden ?? this.hidden,
      locked: locked ?? this.locked,
      volume: volume ?? this.volume,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'order': order,
        'muted': muted,
        'hidden': hidden,
        'locked': locked,
        'volume': volume,
      };

  factory TimelineTrack.fromJson(Map<String, dynamic> json) {
    return TimelineTrack(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Track',
      kind: TrackKind.fromString(json['kind'] as String? ?? 'video'),
      order: (json['order'] as int?) ?? 0,
      muted: (json['muted'] as bool?) ?? false,
      hidden: (json['hidden'] as bool?) ?? false,
      locked: (json['locked'] as bool?) ?? false,
      volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
    );
  }
}
