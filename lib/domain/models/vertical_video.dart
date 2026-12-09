import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/painting.dart' show Alignment, BoxFit, applyBoxFit;

import '../../core/time/rational_time.dart';
import 'clip.dart';
import 'effects.dart';
import 'media_asset.dart';
import 'project.dart';
import 'track.dart';

const fullVideoRegion = Rect.fromLTWH(0, 0, 1, 1);
const minimumVideoRegion = 0.02;

Rect videoFrameRect(Size viewport, Size source) {
  final fit = applyBoxFit(BoxFit.contain, source, viewport).destination;
  return Alignment.center.inscribe(fit, Offset.zero & viewport);
}

Rect boundedVideoRegion(Rect rect) {
  if (!rect.isFinite) return fullVideoRegion;
  final width = rect.width.clamp(minimumVideoRegion, 1.0);
  final height = rect.height.clamp(minimumVideoRegion, 1.0);
  return Rect.fromLTWH(
    rect.left.clamp(0.0, 1 - width),
    rect.top.clamp(0.0, 1 - height),
    width,
    height,
  );
}

Rect dragVideoRegion(
  Rect start,
  Offset delta, {
  int horizontal = 0,
  int vertical = 0,
  bool lockAspect = false,
}) {
  if (horizontal == 0 && vertical == 0) {
    return boundedVideoRegion(start.shift(delta));
  }
  final fixedX = horizontal < 0 ? start.right : start.left;
  final fixedY = vertical < 0 ? start.bottom : start.top;
  final requestedWidth = start.width + delta.dx * horizontal;
  final requestedHeight = start.height + delta.dy * vertical;
  final maxWidth = switch (horizontal) {
    -1 => fixedX,
    1 => 1 - fixedX,
    _ => 2 * math.min(start.center.dx, 1 - start.center.dx),
  };
  final maxHeight = switch (vertical) {
    -1 => fixedY,
    1 => 1 - fixedY,
    _ => 2 * math.min(start.center.dy, 1 - start.center.dy),
  };
  var width = requestedWidth
      .clamp(minimumVideoRegion, math.max(minimumVideoRegion, maxWidth))
      .toDouble();
  var height = requestedHeight
      .clamp(minimumVideoRegion, math.max(minimumVideoRegion, maxHeight))
      .toDouble();
  if (lockAspect) {
    final scaleX = requestedWidth / start.width;
    final scaleY = requestedHeight / start.height;
    final preferred =
        horizontal == 0 ||
            (vertical != 0 && (scaleY - 1).abs() > (scaleX - 1).abs())
        ? scaleY
        : scaleX;
    final minimum = minimumVideoRegion / math.min(start.width, start.height);
    final maximum = math.min(maxWidth / start.width, maxHeight / start.height);
    final scale = preferred
        .clamp(minimum, math.max(minimum, maximum))
        .toDouble();
    width = start.width * scale;
    height = start.height * scale;
  }
  return boundedVideoRegion(
    Rect.fromLTWH(
      horizontal == 0
          ? start.center.dx - width / 2
          : fixedX - (horizontal < 0 ? width : 0.0),
      vertical == 0
          ? start.center.dy - height / 2
          : fixedY - (vertical < 0 ? height : 0.0),
      width,
      height,
    ),
  );
}

enum VerticalLayoutPreset {
  webcamTop('Webcam Top', 'Камера сверху'),
  webcamBottom('Webcam Bottom', 'Камера снизу'),
  pictureInPicture('Picture-in-Picture', 'Картинка в картинке'),
  fullscreen('Fullscreen Gameplay', 'Игра во весь кадр'),
  splitScreen('Split Screen', 'Разделённый экран'),
  centered('Centered Video', 'Видео по центру'),
  blurred('Blurred Background', 'Размытый фон'),
  custom('Custom Layout', 'Своя компоновка');

  const VerticalLayoutPreset(this.english, this.russian);

  final String english;
  final String russian;
  String label(bool isRu) => isRu ? russian : english;

  VerticalLayout get layout => switch (this) {
    webcamTop => const VerticalLayout(
      main: Rect.fromLTRB(0, 0.30, 1, 1),
      webcam: Rect.fromLTRB(0, 0, 1, 0.30),
      showWebcam: true,
    ),
    webcamBottom => const VerticalLayout(
      main: Rect.fromLTRB(0, 0, 1, 0.70),
      webcam: Rect.fromLTRB(0, 0.70, 1, 1),
      showWebcam: true,
    ),
    pictureInPicture => const VerticalLayout(showWebcam: true),
    fullscreen => const VerticalLayout(),
    splitScreen => const VerticalLayout(
      main: Rect.fromLTRB(0, 0, 1, 0.50),
      webcam: Rect.fromLTRB(0, 0.50, 1, 1),
      showWebcam: true,
    ),
    centered => const VerticalLayout(fillMain: false),
    blurred => const VerticalLayout(fillMain: false, blur: true),
    custom => const VerticalLayout(
      main: Rect.fromLTWH(0.05, 0.10, 0.9, 0.8),
      fillMain: false,
    ),
  };
}

class VerticalLayout {
  const VerticalLayout({
    this.main = fullVideoRegion,
    this.webcam = const Rect.fromLTWH(0.60, 0.06, 0.34, 0.22),
    this.showWebcam = false,
    this.fillMain = true,
    this.fillWebcam = true,
    this.blur = false,
    this.padding = 0,
    this.backgroundArgb = 0xFF000000,
  });

  final Rect main;
  final Rect webcam;
  final bool showWebcam;
  final bool fillMain;
  final bool fillWebcam;
  final bool blur;
  final double padding;
  final int backgroundArgb;

  ClipPlacement placement({required bool camera}) {
    final rect = camera ? webcam : main;
    final inset = math.min(
      padding,
      (math.min(rect.width, rect.height) - minimumVideoRegion) / 2,
    );
    return ClipPlacement(
      rect: rect.deflate(math.max(0, inset)),
      fill: camera ? fillWebcam : fillMain,
    );
  }

  VerticalLayout copyWith({
    Rect? main,
    Rect? webcam,
    bool? showWebcam,
    bool? fillMain,
    bool? fillWebcam,
    bool? blur,
    double? padding,
    int? backgroundArgb,
  }) => VerticalLayout(
    main: main ?? this.main,
    webcam: webcam ?? this.webcam,
    showWebcam: showWebcam ?? this.showWebcam,
    fillMain: fillMain ?? this.fillMain,
    fillWebcam: fillWebcam ?? this.fillWebcam,
    blur: blur ?? this.blur,
    padding: padding ?? this.padding,
    backgroundArgb: backgroundArgb ?? this.backgroundArgb,
  );

  Map<String, dynamic> toJson() => {
    'main': ClipPlacement(rect: main, fill: fillMain).toJson(),
    'webcam': ClipPlacement(rect: webcam, fill: fillWebcam).toJson(),
    'showWebcam': showWebcam,
    'blur': blur,
    'padding': padding,
    'backgroundArgb': backgroundArgb,
  };

  factory VerticalLayout.fromJson(Map<String, dynamic> json) {
    final main = ClipPlacement.fromJson(json['main'] as Map<String, dynamic>);
    final webcam = ClipPlacement.fromJson(
      json['webcam'] as Map<String, dynamic>,
    );
    return VerticalLayout(
      main: main.rect,
      webcam: webcam.rect,
      showWebcam: json['showWebcam'] == true,
      fillMain: main.fill,
      fillWebcam: webcam.fill,
      blur: json['blur'] == true,
      padding: (json['padding'] as num).toDouble().clamp(0, 0.15),
      backgroundArgb: (json['backgroundArgb'] as int) | 0xFF000000,
    );
  }
}

class VerticalVideoSource {
  VerticalVideoSource(this.asset, {TimelineClip? clip})
    : clip =
          clip ??
          TimelineClip(
            id: asset.id,
            trackId: 'v1',
            kind: ClipKind.video,
            name: asset.name,
            assetId: asset.id,
            timelineStartUs: 0,
            durationUs: asset.durationUs,
            maxSourceDurationUs: asset.durationUs,
          ),
      isTimelineClip = clip != null;

  final MediaAsset asset;
  final TimelineClip clip;
  final bool isTimelineClip;

  Size get orientedSize =>
      Size(asset.width.toDouble(), asset.height.toDouble());

  FrameRate frameRateFor(VideoProject project) => isTimelineClip
      ? project.fps
      : FrameRate(math.max(1, asset.fpsNum), math.max(1, asset.fpsDen));

  VideoProject compose({
    required VideoProject original,
    required String id,
    required String name,
    required Size output,
    required int inUs,
    required int outUs,
    required Rect main,
    required Rect webcam,
    required VerticalLayout layout,
  }) {
    final duration = outUs - inUs;
    final timelineStart = clip.timelineStartUs + inUs;
    final linkId = '$id-audio-link';
    final visualGroup = '$id-visual';
    final isLayered = layout.showWebcam || layout.blur;
    final linkedAudio = isTimelineClip && clip.linkedGroupId != null
        ? original.clips
              .where(
                (candidate) =>
                    candidate.kind == ClipKind.audio &&
                    candidate.linkedGroupId == clip.linkedGroupId &&
                    candidate.timelineEndUs > timelineStart &&
                    candidate.timelineStartUs < timelineStart + duration,
              )
              .firstOrNull
        : null;
    final sourceTrack = original.tracks
        .where((track) => track.id == clip.trackId)
        .firstOrNull;
    final volume = isTimelineClip
        ? ((sourceTrack?.muted ?? false)
              ? 0.0
              : (clip.volume * (sourceTrack?.volume ?? 1)).clamp(0.0, 4.0))
        : clip.volume;
    final mainClip = clip.copyWith(
      id: '$id-main',
      trackId: 'v1',
      name: clip.name,
      timelineStartUs: 0,
      durationUs: duration,
      sourceInUs: clip.sourceInUs + (inUs * clip.speed).round(),
      volume: linkedAudio == null ? volume : 0.0,
      crop: ClipCrop.fromRect(boundedVideoRegion(main)),
      placement: layout.placement(camera: false),
      transform: clip.transform.trimKeyframesToRange(
        startDeltaUs: inUs,
        newDurationUs: duration,
      ),
      linkedGroupId: linkedAudio == null ? null : linkId,
      clearLinkedGroupId: linkedAudio == null,
      unlinked: false,
      groupId: isLayered ? visualGroup : null,
      clearGroupId: !isLayered,
    );
    final assets = <MediaAsset>[asset];
    final clips = <TimelineClip>[
      if (layout.blur)
        mainClip.copyWith(
          id: '$id-background',
          trackId: 'background',
          name: 'Background',
          volume: 0,
          videoOnly: true,
          crop: const ClipCrop(),
          placement: const ClipPlacement(fill: true),
          transform: const ClipTransform(),
          effects: const ClipEffects(blurRadius: 30),
          clearLinkedGroupId: true,
        ),
      mainClip,
      if (layout.showWebcam)
        mainClip.copyWith(
          id: '$id-webcam',
          trackId: 'v2',
          name: 'Webcam',
          volume: 0,
          videoOnly: true,
          crop: ClipCrop.fromRect(boundedVideoRegion(webcam)),
          placement: layout.placement(camera: true),
          transform: const ClipTransform(),
          clearLinkedGroupId: true,
        ),
    ];
    if (linkedAudio != null) {
      final audioAsset = original.assetById(linkedAudio.assetId);
      if (audioAsset != null && audioAsset.id != asset.id) {
        assets.add(audioAsset);
      }
      final audioTrack = original.tracks
          .where((track) => track.id == linkedAudio.trackId)
          .firstOrNull;
      final start = math.max(timelineStart, linkedAudio.timelineStartUs);
      final end = math.min(timelineStart + duration, linkedAudio.timelineEndUs);
      clips.add(
        linkedAudio.copyWith(
          id: '$id-audio',
          trackId: 'a1',
          timelineStartUs: start - timelineStart,
          sourceInUs:
              linkedAudio.sourceInUs +
              ((start - linkedAudio.timelineStartUs) * linkedAudio.speed)
                  .round(),
          durationUs: end - start,
          volume: (audioTrack?.muted ?? false)
              ? 0
              : linkedAudio.volume * (audioTrack?.volume ?? 1),
          linkedGroupId: linkId,
          groupId: isLayered ? visualGroup : null,
          clearGroupId: !isLayered,
        ),
      );
    }
    final base = VideoProject.createDefault(id: id, name: name);
    return base.copyWith(
      width: output.width.toInt(),
      height: output.height.toInt(),
      fps: frameRateFor(original),
      masterVolume: original.masterVolume,
      masterMuted: original.masterMuted,
      backgroundArgb: layout.backgroundArgb,
      tracks: [
        if (layout.blur)
          const TimelineTrack(
            id: 'background',
            name: 'Background',
            kind: TrackKind.video,
            order: -1,
          ),
        for (final track in base.tracks)
          track.id == 'v2' && layout.showWebcam
              ? track.copyWith(name: 'Webcam')
              : track,
      ],
      assets: assets,
      clips: clips,
      markers: isTimelineClip
          ? original.markers
                .where(
                  (marker) =>
                      marker.positionUs >= timelineStart &&
                      marker.positionUs < timelineStart + duration,
                )
                .map(
                  (marker) => marker.copyWith(
                    id: '$id-${marker.id}',
                    positionUs: marker.positionUs - timelineStart,
                  ),
                )
                .toList()
          : const [],
    );
  }
}
