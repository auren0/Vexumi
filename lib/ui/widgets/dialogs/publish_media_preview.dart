import 'dart:async';
import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/clip.dart';
import '../../../domain/models/media_asset.dart';
import '../../../domain/models/project.dart';
import '../../../integrations/verified_publish_media.dart';
import '../../../native/engine_controller.dart';
import '../../../state/playback_provider.dart';
import '../common/property_slider.dart';

class PublishMediaPreview extends ConsumerStatefulWidget {
  const PublishMediaPreview({
    super.key,
    required this.path,
    required this.media,
    required this.isRu,
  });

  final String path;
  final VerifiedPublishMedia media;
  final bool isRu;

  @override
  ConsumerState<PublishMediaPreview> createState() =>
      _PublishMediaPreviewState();
}

class _PublishMediaPreviewState extends ConsumerState<PublishMediaPreview> {
  EngineController? _engine;
  Timer? _poll;
  int _position = 0;
  bool _playing = false;
  bool _muted = false;
  late final int _lastFrameUs;
  double _gain = 1;

  int get _duration =>
      widget.media.containerDurationUs ?? widget.media.videoDurationUs ?? 0;
  String _tr(String en, String ru) => widget.isRu ? ru : en;

  @override
  void initState() {
    super.initState();
    final media = widget.media;
    final fps = media.fpsNum != null && media.fpsDen != null
        ? FrameRate(media.fpsNum!, media.fpsDen!)
        : FrameRate.fps30;
    final videoEnd = media.videoDurationUs ?? _duration;
    final end = math.max(0, videoEnd - 1);
    final nearest = fps.usToFrame(end);
    _lastFrameUs = fps.frameToUs(
      fps.frameToUs(nearest) > end ? nearest - 1 : nearest,
    );
    final scale = math.min(
      1.0,
      720 / math.max(media.displayWidth, media.displayHeight),
    );
    final engine = EngineController(
      initialWidth: math.max(1, (media.displayWidth * scale).round()),
      initialHeight: math.max(1, (media.displayHeight * scale).round()),
      cacheBudgetMb: 64,
    );
    final name = p.basename(widget.path);
    final project = VideoProject.createDefault(id: 'publish-preview').copyWith(
      width: media.displayWidth,
      height: media.displayHeight,
      fps: fps,
      assets: [
        MediaAsset(
          id: 'mp4',
          name: name,
          filePath: widget.path,
          type: MediaAssetType.video,
          durationUs: _duration,
          hasVideo: media.hasVideo,
          hasAudio: media.hasAudio,
          width: media.displayWidth,
          height: media.displayHeight,
          fpsNum: fps.num,
          fpsDen: fps.den,
          audioSampleRate: media.sampleRate ?? 0,
          audioChannels: media.channels ?? 0,
        ),
      ],
      clips: [
        TimelineClip(
          id: 'mp4-video',
          trackId: 'v1',
          kind: ClipKind.video,
          name: name,
          assetId: 'mp4',
          timelineStartUs: 0,
          durationUs: _duration,
          maxSourceDurationUs: _duration,
          videoOnly: !media.hasAudio,
        ),
      ],
    );
    if (_duration <= 0 ||
        engine.textureId < 0 ||
        !engine.syncTimelineJson(project.toEngineTimelineJson())) {
      engine.dispose();
      return;
    }
    _engine = engine;
    engine.seekUs(0);
  }

  @override
  void dispose() {
    _poll?.cancel();
    _engine?.dispose();
    super.dispose();
  }

  void _pause() {
    _engine?.pause();
    _poll?.cancel();
    _poll = null;
    if (_playing) setState(() => _playing = false);
  }

  void _togglePlayback() {
    if (_playing) {
      _pause();
      return;
    }
    if (ref.read(playbackProvider).isPlaying) return;
    final engine = _engine;
    if (engine == null) return;
    if (_position >= _duration - 1000) _seek(0);
    engine.play();
    setState(() => _playing = true);
    _poll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final snapshot = engine.readPlaybackState();
      setState(() => _position = snapshot.positionUs.clamp(0, _duration));
      if (!snapshot.isPlaying) {
        _pause();
        engine.seekUs(_lastFrameUs);
      }
    });
  }

  void _seek(int position) {
    final target = position.clamp(0, _duration);
    setState(() => _position = target);
    _engine?.seekUs(math.min(target, _lastFrameUs));
  }

  void _applyGain() => _engine?.setAudioGain(_muted ? 0 : _gain, monitor: true);

  String _time(int us) {
    final duration = Duration(microseconds: us);
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    final millis = ((duration.inMilliseconds % 1000) ~/ 100);
    return '${duration.inMinutes}:$seconds.$millis';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(playbackProvider.select((state) => state.isPlaying), (
      _,
      playing,
    ) {
      if (playing) _pause();
    });
    final editorPlaying = ref.watch(
      playbackProvider.select((state) => state.isPlaying),
    );
    final engine = _engine;
    if (engine == null) {
      return Text(_tr('Preview unavailable.', 'Предпросмотр недоступен.'));
    }
    final colors = VexumiColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 232,
          child: ColoredBox(
            color: colors.surface,
            child: Center(
              child: AspectRatio(
                aspectRatio: widget.media.frameAspect,
                child: Texture(textureId: engine.textureId),
              ),
            ),
          ),
        ),
        Row(
          children: [
            IconButton(
              tooltip: _playing
                  ? _tr('Pause', 'Пауза')
                  : _tr('Play', 'Воспроизвести'),
              onPressed: editorPlaying ? null : _togglePlayback,
              icon: Icon(
                _playing
                    ? FluentIcons.pause_20_regular
                    : FluentIcons.play_20_regular,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context)
                    .copyWith(showValueIndicator: ShowValueIndicator.never),
                child: PropertySlider(
                  slider: Slider(
                    value: _position / _duration,
                    onChangeStart: (_) => _pause(),
                    onChanged: (fraction) =>
                        _seek((fraction * _duration).round()),
                    semanticFormatterCallback: (fraction) =>
                        '${_tr('Preview position', 'Позиция предпросмотра')} ${_time((fraction * _duration).round())}',
                  ),
                ),
              ),
            ),
            Text('${_time(_position)} / ${_time(_duration)}'),
          ],
        ),
        if (editorPlaying)
          Text(
            _tr(
              'Pause editor playback to play this preview.',
              'Поставьте редактор на паузу для воспроизведения.',
            ),
          ),
        if (widget.media.hasAudio)
          Row(
            children: [
              IconButton(
                tooltip: _muted
                    ? _tr('Unmute preview', 'Включить звук предпросмотра')
                    : _tr('Mute preview', 'Выключить звук предпросмотра'),
                onPressed: () => setState(() {
                  _muted = !_muted;
                  _applyGain();
                }),
                icon: Icon(
                  _muted
                      ? FluentIcons.speaker_mute_20_regular
                      : FluentIcons.speaker_2_20_regular,
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context)
                      .copyWith(showValueIndicator: ShowValueIndicator.never),
                  child: PropertySlider(
                    slider: Slider(
                      value: _gain,
                      onChanged: (gain) => setState(() {
                        _gain = gain;
                        _applyGain();
                      }),
                      semanticFormatterCallback: (gain) =>
                          '${_tr('Preview volume', 'Громкость предпросмотра')} ${(gain * 100).round()}%',
                    ),
                  ),
                ),
              ),
              Text('${(_gain * 100).round()}%'),
            ],
          ),
      ],
    );
  }
}
