import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/cupertino.dart' show CupertinoSlider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../ai/ai_models.dart';
import '../../../ai/vexumi_ai_service.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/clip.dart';
import '../../../domain/models/effects.dart';
import '../../../domain/models/media_asset.dart';
import '../../../domain/models/project.dart';
import '../../../domain/models/vertical_video.dart';
import '../../../integrations/platform_integrations_service.dart';
import '../../../native/engine_controller.dart';
import '../../../state/app_services_provider.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/compact_switch_tile.dart';
import 'export_dialog.dart';
import 'publishing_center_dialog.dart';
import 'vertical_region_preview.dart';

Future<void> showVerticalVideoStudio(
  BuildContext context,
  WidgetRef ref, {
  TimelineClip? clip,
  MediaAsset? asset,
  int? inUs,
  int? outUs,
  VerticalLayoutPreset? layoutPreset,
}) async {
  final project = ref.read(projectProvider).project;
  final selected =
      clip ??
      (asset == null
          ? project.clipById(ref.read(playbackProvider).selectedClipId)
          : null);
  ref.read(playbackProvider.notifier).pause();
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _VerticalVideoStudio(
      original: project,
      asset: asset,
      clip: selected,
      inUs: inUs,
      outUs: outUs,
      layoutPreset: layoutPreset,
    ),
  );
}

typedef _Composition = ({
  Rect main,
  Rect webcam,
  VerticalLayout layout,
  VerticalLayoutPreset? preset,
});

class _VerticalVideoStudio extends ConsumerStatefulWidget {
  const _VerticalVideoStudio({
    required this.original,
    this.asset,
    this.clip,
    this.inUs,
    this.outUs,
    this.layoutPreset,
  });

  final VideoProject original;
  final MediaAsset? asset;
  final TimelineClip? clip;
  final int? inUs;
  final int? outUs;
  final VerticalLayoutPreset? layoutPreset;

  @override
  ConsumerState<_VerticalVideoStudio> createState() =>
      _VerticalVideoStudioState();
}

class _VerticalVideoStudioState extends ConsumerState<_VerticalVideoStudio> {
  static const _presetsKey = 'vertical_layout_presets';
  static const _formats = [
    Size(1080, 1920),
    Size(720, 1280),
    Size(1080, 1080),
    Size(1080, 1350),
    Size(1920, 1080),
  ];

  final _sources = <VerticalVideoSource>[];
  final _presets = <String, VerticalLayout>{};
  final _undo = <_Composition>[];
  final _redo = <_Composition>[];
  final _playhead = ValueNotifier<int>(0);
  late final String _id;
  late _Composition _composition;
  _Composition? _dragStart;
  EngineController? _sourceEngine;
  EngineController? _resultEngine;
  Timer? _previewTimer;
  Timer? _geometryTimer;
  AiCancellationToken? _cameraDetection;
  int _sourceIndex = 0;
  int _inUs = 0;
  int _outUs = 1;
  int _rawSourcePosition = -1;
  int _formatIndex = 0;
  Size _output = _formats.first;
  bool _editWebcam = false;
  bool _lockAspect = false;
  bool _placementMode = false;
  bool _safeZones = false;
  bool _loop = false;
  bool _generateSubtitles = false;
  bool _working = false;
  String? _savedPreset;
  String? _error;

  VerticalVideoSource get _source => _sources[_sourceIndex];
  FrameRate get _fps => _source.frameRateFor(widget.original);
  int get _duration => _source.clip.durationUs;
  bool get _playing => _previewTimer != null;
  bool get _isRu => ref.read(settingsProvider).language == AppLanguage.ru;
  String _tr(String en, String ru) => _isRu ? ru : en;

  Future<void> _chooseSourceFile() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Video',
          extensions: ['mp4', 'mov', 'mkv', 'webm', 'm4v', 'avi', 'mts'],
        ),
      ],
    );
    if (file == null || !mounted) return;
    final existing = _sources.indexWhere(
      (source) =>
          !source.isTimelineClip && p.equals(source.asset.filePath, file.path),
    );
    if (existing >= 0) {
      setState(() {
        _sourceIndex = existing;
        _resetSource();
      });
      return;
    }
    setState(() {
      _pause();
      _working = true;
      _error = null;
    });
    ProbedMediaResult? media;
    try {
      media = await ref
          .read(engineControllerProvider)
          .probeMediaAsync(file.path);
    } on Exception {
      media = null;
    }
    if (!mounted) return;
    final details = media;
    setState(() {
      _working = false;
      if (details == null ||
          !details.valid ||
          !details.hasVideo ||
          details.durationUs <= 0 ||
          details.width <= 0 ||
          details.height <= 0) {
        _error = _tr(
          'Could not read the video file.',
          'Не удалось прочитать видеофайл.',
        );
        return;
      }
      _sources.add(
        VerticalVideoSource(
          MediaAsset(
            id: ref.read(projectProvider.notifier).newProjectId(),
            name: p.basename(file.path),
            filePath: file.path,
            type: MediaAssetType.video,
            durationUs: details.durationUs,
            width: details.width,
            height: details.height,
            fpsNum: details.fpsNum,
            fpsDen: details.fpsDen,
            hasVideo: true,
            hasAudio: details.hasAudio,
            audioChannels: details.audioChannels,
            audioSampleRate: details.audioSampleRate,
          ),
        ),
      );
      _sourceIndex = _sources.length - 1;
      _resetSource();
    });
  }

  @override
  void initState() {
    super.initState();
    _id = ref.read(projectProvider.notifier).newProjectId();
    final assets = <String, MediaAsset>{
      for (final asset in widget.original.assets) asset.id: asset,
    };
    final suppliedAsset = widget.asset;
    if (suppliedAsset != null) assets[suppliedAsset.id] = suppliedAsset;
    assets.removeWhere(
      (_, asset) =>
          asset.type != MediaAssetType.video ||
          asset.isMissing ||
          asset.durationUs <= 0 ||
          asset.width <= 0 ||
          asset.height <= 0,
    );
    for (final clip in widget.original.clips) {
      final asset = assets[clip.assetId];
      if (clip.kind == ClipKind.video && clip.durationUs > 0 && asset != null) {
        _sources.add(VerticalVideoSource(asset, clip: clip));
      }
    }
    _sources.addAll(assets.values.map(VerticalVideoSource.new));
    final selected = _sources.indexWhere(
      (source) => widget.asset != null
          ? !source.isTimelineClip && source.asset.id == widget.asset!.id
          : source.isTimelineClip && source.clip.id == widget.clip?.id,
    );
    if (selected >= 0) _sourceIndex = selected;
    _loadPresets();
    if (ref.read(engineControllerProvider).textureId >= 0) {
      _sourceEngine = EngineController(cacheBudgetMb: 48);
      _resultEngine = EngineController(cacheBudgetMb: 64);
      final settings = ref.read(settingsProvider);
      _resultEngine?.setAudioGain(
        settings.monitorMuted ? 0 : settings.monitorVolume,
        monitor: true,
      );
    }
    if (_sources.isNotEmpty) {
      _resetSource(inUs: widget.inUs, outUs: widget.outUs);
    }
  }

  void _loadPresets() {
    final stored = ref.read(sqliteCacheProvider).getSetting(_presetsKey);
    if (stored == null) return;
    try {
      final names = jsonDecode(stored) as Map<String, dynamic>;
      for (final entry in names.entries) {
        try {
          _presets[entry.key] = VerticalLayout.fromJson(
            entry.value as Map<String, dynamic>,
          );
        } on TypeError {
          // An invalid entry should not hide the other saved presets.
        }
      }
    } on FormatException {
      return;
    } on TypeError {
      return;
    }
  }

  void _storePresets() {
    ref
        .read(sqliteCacheProvider)
        .saveSetting(
          _presetsKey,
          jsonEncode(
            _presets.map((name, layout) => MapEntry(name, layout.toJson())),
          ),
        );
  }

  void _resetSource({int? inUs, int? outUs}) {
    _pause();
    _cameraDetection?.cancel();
    _cameraDetection = null;
    final webcam = ref.read(vexumiAiProvider).webcamConfig.effectiveSourceCrop;
    final preset = widget.layoutPreset ?? VerticalLayoutPreset.fullscreen;
    final clip = _source.clip;
    _composition = (
      main: boundedVideoRegion(clip.crop.sourceRect),
      webcam: boundedVideoRegion(webcam.sourceRect),
      layout: clip.placement == null
          ? preset.layout
          : preset.layout.copyWith(
              main: clip.placement!.rect,
              fillMain: clip.placement!.fill,
            ),
      preset: clip.placement == null ? preset : null,
    );
    _undo.clear();
    _redo.clear();
    _dragStart = null;
    _editWebcam = false;
    _savedPreset = null;
    _inUs = _fps
        .snapToFrameUs(inUs ?? 0)
        .clamp(
          0,
          _frameAtOrBefore(math.max(0, _duration - _fps.frameDurationUs)),
        );
    _outUs = outUs == null
        ? _duration
        : _fps
              .snapToFrameUs(outUs)
              .clamp(
                math.min(_duration, _inUs + _fps.frameDurationUs),
                _duration,
              );
    _playhead.value = _inUs;
    final oriented = _source.orientedSize;
    final raw = VideoProject.createDefault(id: '$_id-source').copyWith(
      width: oriented.width.toInt(),
      height: oriented.height.toInt(),
      fps: _fps,
      assets: [_source.asset],
      clips: [
        clip.copyWith(
          trackId: 'v1',
          timelineStartUs: 0,
          volume: 0,
          crop: const ClipCrop(),
          clearPlacement: true,
          transform: const ClipTransform(),
          effects: const ClipEffects(),
          transitionIn: const ClipTransition(),
          transitionOut: const ClipTransition(),
        ),
      ],
    );
    _setPreviewResolution(_sourceEngine, oriented, 720);
    _sourceEngine?.syncTimelineJson(raw.toEngineTimelineJson());
    _rawSourcePosition = -1;
    _syncResult(seek: true);
  }

  void _setPreviewResolution(EngineController? engine, Size size, int maxSide) {
    if (engine == null) return;
    final scale = math.min(1.0, maxSide / size.longestSide);
    engine.setPreviewResolution(
      (size.width * scale).round(),
      (size.height * scale).round(),
    );
  }

  VideoProject _result() => _source.compose(
    original: widget.original,
    id: _id,
    name: '${widget.original.name} · ${_tr('Vertical', 'Вертикальная версия')}',
    output: _output,
    inUs: _inUs,
    outUs: _outUs,
    main: _composition.main,
    webcam: _composition.webcam,
    layout: _composition.layout,
  );

  void _syncResult({bool seek = false}) {
    _geometryTimer?.cancel();
    _geometryTimer = null;
    if (_resultEngine != null) {
      _setPreviewResolution(_resultEngine, _output, 720);
      final result = _result();
      _resultEngine?.syncTimelineJson(result.toEngineTimelineJson());
    }
    if (seek) _seek(_playhead.value);
  }

  void _seek(int timeUs) {
    _playhead.value = timeUs.clamp(_inUs, _lastFrame);
    _resultEngine?.seekUs(_playhead.value - _inUs);
    _seekSource(_playhead.value);
  }

  int _frameAtOrBefore(int timeUs) {
    final frame = _fps.usToFrame(timeUs);
    return _fps.frameToUs(_fps.frameToUs(frame) > timeUs ? frame - 1 : frame);
  }

  int get _lastFrame => math.max(_inUs, _frameAtOrBefore(_outUs - 1));

  void _seekSource(int timeUs) {
    final frame = _fps.snapToFrameUs(timeUs).clamp(0, _duration - 1);
    if (_rawSourcePosition == frame) return;
    _rawSourcePosition = frame;
    _sourceEngine?.seekUs(frame);
  }

  void _togglePlayback() {
    if (_playing) {
      setState(_pause);
      return;
    }
    final engine = _resultEngine;
    if (engine == null || engine.textureId < 0) return;
    if (_playhead.value >= _lastFrame) _seek(_inUs);
    engine.play();
    setState(() {
      _previewTimer = Timer.periodic(const Duration(milliseconds: 33), (_) {
        final playback = engine.readPlaybackState();
        if (!playback.isPlaying || playback.positionUs >= _outUs - _inUs) {
          if (_loop) {
            _seek(_inUs);
            engine.play();
          } else {
            setState(_pause);
            _seek(_lastFrame);
          }
        } else {
          _playhead.value = _fps
              .snapToFrameUs(_inUs + playback.positionUs)
              .clamp(_inUs, _lastFrame);
          _seekSource(_playhead.value);
        }
      });
    });
  }

  void _pause() {
    _previewTimer?.cancel();
    _previewTimer = null;
    _resultEngine?.pause();
  }

  void _setRange({int? start, int? end}) {
    setState(() {
      _pause();
      if (start != null) {
        _inUs = _fps
            .snapToFrameUs(start)
            .clamp(
              0,
              _frameAtOrBefore(math.max(0, _outUs - _fps.frameDurationUs)),
            );
      }
      if (end != null) {
        _outUs = _fps
            .snapToFrameUs(end)
            .clamp(
              math.min(_duration, _inUs + _fps.frameDurationUs),
              _duration,
            );
      }
      _syncResult(seek: true);
    });
  }

  void _record(_Composition before) {
    _undo.add(before);
    if (_undo.length > 100) _undo.removeAt(0);
    _redo.clear();
  }

  void _edit(_Composition next) {
    _record(_composition);
    setState(() {
      _composition = next;
      _savedPreset = null;
      if (!next.layout.showWebcam) _editWebcam = false;
      _syncResult();
    });
  }

  void _historyStep(List<_Composition> from, List<_Composition> to) {
    if (from.isEmpty) return;
    setState(() {
      to.add(_composition);
      _composition = from.removeLast();
      if (!_composition.layout.showWebcam) _editWebcam = false;
      _savedPreset = null;
      _syncResult();
    });
  }

  void _changeLayout(VerticalLayout layout, {VerticalLayoutPreset? preset}) {
    _edit((
      main: _composition.main,
      webcam: _composition.webcam,
      layout: layout,
      preset: preset,
    ));
  }

  Future<void> _suggestWebcam() async {
    final token = AiCancellationToken();
    final source = _source;
    final time =
        source.clip.sourceInUs + (_playhead.value * source.clip.speed).round();
    final originalCrop = _composition.webcam;
    setState(() {
      _cameraDetection = token;
      _error = null;
    });
    ClipCrop? crop;
    try {
      crop = await ref
          .read(vexumiAiProvider.notifier)
          .suggestWebcamRegion(
            source.asset,
            time.clamp(0, source.asset.durationUs - 1),
            cancelToken: token,
          );
    } on Exception {
      crop = null;
    }
    if (!mounted || token.isCancelled) return;
    setState(() => _cameraDetection = null);
    if (_composition.webcam != originalCrop) return;
    if (crop == null) {
      setState(
        () => _error = _tr(
          'No webcam region was suggested. Draw it manually or check the vision model settings.',
          'Рамка не определена. Выделите её вручную или проверьте настройки модели с поддержкой изображений.',
        ),
      );
      return;
    }
    _edit((
      main: _composition.main,
      webcam: crop.sourceRect,
      layout: _composition.layout.copyWith(showWebcam: true),
      preset: _composition.preset,
    ));
    setState(() {
      _editWebcam = true;
      _placementMode = false;
    });
  }

  _Composition _withRegion(Rect rect, {required bool placement}) {
    final layout = _composition.layout;
    if (placement && rect == (_editWebcam ? layout.webcam : layout.main)) {
      return _composition;
    }
    return (
      main: !placement && !_editWebcam ? rect : _composition.main,
      webcam: !placement && _editWebcam ? rect : _composition.webcam,
      layout: placement
          ? (_editWebcam
                ? layout.copyWith(webcam: rect)
                : layout.copyWith(main: rect))
          : layout,
      preset: placement ? null : _composition.preset,
    );
  }

  void _dragRegion(Rect rect, {required bool placement}) {
    setState(() => _composition = _withRegion(rect, placement: placement));
    if (_resultEngine == null) return;
    _geometryTimer ??= Timer(const Duration(milliseconds: 16), _applyGeometry);
  }

  void _applyGeometry() {
    _geometryTimer?.cancel();
    _geometryTimer = null;
    final camera = _editWebcam;
    final crop = ClipCrop.fromRect(
      camera ? _composition.webcam : _composition.main,
    );
    final placement = _composition.layout.placement(camera: camera);
    final engine = _resultEngine;
    if (engine != null &&
        !engine.previewClipGeometry(
          camera ? '$_id-webcam' : '$_id-main',
          crop,
          placement,
        )) {
      _syncResult();
    }
  }

  void _endDrag({bool cancel = false}) {
    final before = _dragStart;
    if (before == null) return;
    setState(() {
      _dragStart = null;
      if (cancel) {
        _composition = before;
      } else if (before != _composition) {
        _record(before);
        _savedPreset = null;
      }
      _applyGeometry();
    });
  }

  Future<void> _continueEditing() async {
    _pause();
    setState(() {
      _working = true;
      _error = null;
    });
    final opened = await ref
        .read(projectProvider.notifier)
        .openDerivedProject(_result(), originalId: widget.original.id);
    if (!mounted) return;
    if (opened) {
      if (_generateSubtitles && !ref.read(settingsProvider).aiDisabled) {
        unawaited(
          ref
              .read(vexumiAiProvider.notifier)
              .applySubtitlesToCurrentProject(language: _isRu ? 'ru' : 'en'),
        );
      }
      Navigator.of(context).pop();
    } else {
      setState(() {
        _working = false;
        _error = _tr(
          'Could not save the separate project.',
          'Не удалось сохранить отдельный проект.',
        );
      });
    }
  }

  Future<void> _export({required bool publish}) async {
    setState(_pause);
    final project = _result();
    final path = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ExportDialog(project: project),
    );
    if (!mounted || !publish || path == null) return;
    final integrations = ref.read(platformIntegrationsProvider);
    if (integrations.isPublishing) {
      setState(
        () => _error = _tr(
          'A publication is already running.',
          'Публикация уже выполняется.',
        ),
      );
      return;
    }
    ref.read(platformIntegrationsProvider.notifier).discardVerifiedExport();
    await showDialog<void>(
      context: context,
      builder: (_) => PublishingCenterDialog(
        project: project,
        exportedPath: path,
        sourceProjectId: widget.original.id,
      ),
    );
  }

  Future<void> _namePreset({String? existing}) async {
    final formKey = GlobalKey<FormState>();
    var name = existing ?? '';
    final selected = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          existing == null
              ? _tr('Save layout preset', 'Сохранить шаблон')
              : _tr('Rename layout preset', 'Переименовать шаблон'),
        ),
        content: Form(
          key: formKey,
          child: TextFormField(
            autofocus: true,
            initialValue: name,
            maxLength: 64,
            decoration: InputDecoration(labelText: _tr('Name', 'Название')),
            onChanged: (text) => name = text.trim(),
            validator: (_) =>
                name.isEmpty || (_presets.containsKey(name) && name != existing)
                ? _tr('Enter a unique name', 'Введите уникальное название')
                : null,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_tr('Cancel', 'Отмена')),
          ),
          FilledButton(
            onPressed: () {
              if (formKey.currentState!.validate()) {
                Navigator.pop(context, name);
              }
            },
            child: Text(_tr('Save', 'Сохранить')),
          ),
        ],
      ),
    );
    if (!mounted || selected == null) return;
    setState(() {
      final layout = existing == null
          ? _composition.layout
          : _presets.remove(existing)!;
      _presets[selected] = layout;
      _savedPreset = selected;
      _storePresets();
    });
  }

  void _deletePreset() {
    setState(() {
      _presets.remove(_savedPreset);
      _savedPreset = null;
      _storePresets();
    });
  }

  Widget _numberField(
    String label,
    String value,
    ValueChanged<String> commit, {
    double width = 130,
    bool decimal = false,
  }) => SizedBox(
    width: width,
    child: TextFormField(
      key: ValueKey((label, value)),
      initialValue: value,
      keyboardType: TextInputType.numberWithOptions(decimal: decimal),
      decoration: InputDecoration(labelText: label, isDense: true),
      onFieldSubmitted: commit,
      onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
    ),
  );

  Widget _regionNumbers() {
    final layout = _composition.layout;
    final rect = _placementMode
        ? (_editWebcam ? layout.webcam : layout.main)
        : (_editWebcam ? _composition.webcam : _composition.main);
    final values = [rect.left, rect.top, rect.width, rect.height];
    final labels = [
      'X %',
      'Y %',
      _tr('Width %', 'Ширина %'),
      _tr('Height %', 'Высота %'),
    ];
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < values.length; i++)
          _numberField(
            labels[i],
            (values[i] * 100).toStringAsFixed(2),
            (text) {
              final parsed = double.tryParse(text.replaceAll(',', '.'));
              if (parsed == null || !parsed.isFinite) return;
              final next = [...values]..[i] = parsed / 100;
              var region = Rect.fromLTWH(next[0], next[1], next[2], next[3]);
              if (_lockAspect && i > 1) {
                region = dragVideoRegion(
                  rect,
                  Offset(next[2] - rect.width, next[3] - rect.height),
                  horizontal: i == 2 ? 1 : 0,
                  vertical: i == 3 ? 1 : 0,
                  lockAspect: true,
                );
              }
              _edit(
                _withRegion(
                  boundedVideoRegion(region),
                  placement: _placementMode,
                ),
              );
            },
            width: 123,
            decimal: true,
          ),
      ],
    );
  }

  Widget _formatSettings() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<int>(
          initialValue: _formatIndex,
          decoration: InputDecoration(
            labelText: _tr('Output format', 'Формат результата'),
          ),
          isExpanded: true,
          items: [
            for (var i = 0; i < _formats.length; i++)
              DropdownMenuItem(
                value: i,
                child: Text(
                  '${_formats[i].width.toInt()} × ${_formats[i].height.toInt()}',
                ),
              ),
            DropdownMenuItem(
              value: _formats.length,
              child: Text(_tr('Custom resolution', 'Своё разрешение')),
            ),
          ],
          onChanged: (index) {
            if (index == null) return;
            setState(() {
              _formatIndex = index;
              if (index < _formats.length) _output = _formats[index];
              _syncResult();
            });
          },
        ),
        if (_formatIndex == _formats.length) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final isWidth in [true, false])
                _numberField(
                  isWidth
                      ? _tr('Width (px)', 'Ширина (px)')
                      : _tr('Height (px)', 'Высота (px)'),
                  (isWidth ? _output.width : _output.height).toInt().toString(),
                  (value) {
                    final size = int.tryParse(value);
                    if (size == null ||
                        size < 16 ||
                        size > 4096 ||
                        size.isOdd) {
                      setState(
                        () => _error = _tr(
                          'Use even dimensions from 16 to 4096 pixels.',
                          'Введите чётный размер от 16 до 4096 пикселей.',
                        ),
                      );
                      return;
                    }
                    setState(() {
                      _error = null;
                      _output = Size(
                        isWidth ? size.toDouble() : _output.width,
                        isWidth ? _output.height : size.toDouble(),
                      );
                      _syncResult();
                    });
                  },
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _layoutSettings({required bool hasVisionProvider}) {
    final layout = _composition.layout;
    final selected = _savedPreset != null
        ? (null, _savedPreset)
        : (_composition.preset ?? VerticalLayoutPreset.custom, null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _formatSettings(),
        const SizedBox(height: 10),
        DropdownButtonFormField<(VerticalLayoutPreset?, String?)>(
          key: ValueKey(selected),
          initialValue: selected,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _tr('Layout preset', 'Шаблон компоновки'),
          ),
          items: [
            for (final preset in VerticalLayoutPreset.values)
              DropdownMenuItem(
                value: (preset, null),
                child: Text(preset.label(_isRu)),
              ),
            for (final name in _presets.keys)
              DropdownMenuItem(
                value: (null, name),
                child: Text(name, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (selection) {
            if (selection == null) return;
            final (preset, name) = selection;
            _changeLayout(preset?.layout ?? _presets[name]!, preset: preset);
            setState(() => _savedPreset = name);
          },
        ),
        Wrap(
          spacing: 4,
          children: [
            TextButton(
              onPressed: _namePreset,
              child: Text(_tr('Save preset', 'Сохранить шаблон')),
            ),
            if (_savedPreset case final name?) ...[
              TextButton(
                onPressed: () => _namePreset(existing: name),
                child: Text(_tr('Rename', 'Переименовать')),
              ),
              TextButton(
                onPressed: _deletePreset,
                child: Text(_tr('Delete', 'Удалить')),
              ),
            ],
          ],
        ),
        CompactSwitchTile(
          title: _tr('Webcam layer', 'Слой веб-камеры'),
          value: layout.showWebcam,
          onChanged: (value) =>
              _changeLayout(layout.copyWith(showWebcam: value)),
        ),
        if (hasVisionProvider)
          Tooltip(
            message: _tr(
              'Sends one frame to the configured vision provider.',
              'Один кадр отправляется настроенной модели с поддержкой изображений.',
            ),
            child: TextButton(
              onPressed: _cameraDetection == null ? _suggestWebcam : null,
              child: Text(
                _cameraDetection == null
                    ? _tr(
                        'Suggest webcam region with AI',
                        'Предложить рамку веб-камеры с ИИ',
                      )
                    : _tr('Analyzing frame…', 'Анализ кадра…'),
              ),
            ),
          ),
        if (layout.showWebcam)
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(
                value: false,
                label: Text(_tr('Main video', 'Основное видео')),
              ),
              ButtonSegment(
                value: true,
                label: Text(_tr('Webcam', 'Веб-камера')),
              ),
            ],
            selected: {_editWebcam},
            onSelectionChanged: (values) =>
                setState(() => _editWebcam = values.single),
          ),
        const SizedBox(height: 6),
        CompactSwitchTile(
          title: _tr('Edit output placement', 'Менять положение в результате'),
          value: _placementMode,
          onChanged: (value) => setState(() => _placementMode = value),
        ),
        CompactSwitchTile(
          title: _tr('Lock aspect ratio', 'Зафиксировать пропорции'),
          value: _lockAspect,
          onChanged: (value) => setState(() => _lockAspect = value),
        ),
        const SizedBox(height: 6),
        _regionNumbers(),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () {
              final defaults =
                  (_composition.preset ?? VerticalLayoutPreset.fullscreen)
                      .layout;
              final reset = _placementMode
                  ? (_editWebcam ? defaults.webcam : defaults.main)
                  : _editWebcam
                  ? boundedVideoRegion(
                      ref
                          .read(vexumiAiProvider)
                          .webcamConfig
                          .effectiveSourceCrop
                          .sourceRect,
                    )
                  : fullVideoRegion;
              _edit(_withRegion(reset, placement: _placementMode));
            },
            child: Text(_tr('Reset region', 'Сбросить область')),
          ),
        ),
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text(_tr('Fit', 'Вписать'))),
            ButtonSegment(value: true, label: Text(_tr('Fill', 'Заполнить'))),
          ],
          selected: {_editWebcam ? layout.fillWebcam : layout.fillMain},
          onSelectionChanged: (values) => _changeLayout(
            _editWebcam
                ? layout.copyWith(fillWebcam: values.single)
                : layout.copyWith(fillMain: values.single),
          ),
        ),
        const SizedBox(height: 6),
        CompactSwitchTile(
          title: _tr('Blur background', 'Размыть фон'),
          value: layout.blur,
          onChanged: (value) => _changeLayout(layout.copyWith(blur: value)),
        ),
        CompactSwitchTile(
          title: _tr('Approximate safe zones', 'Примерные безопасные зоны'),
          value: _safeZones,
          onChanged: (value) => setState(() => _safeZones = value),
        ),
        if (!ref.watch(settingsProvider.select((v) => v.aiDisabled)))
          CompactSwitchTile(
            title: _tr(
              'Generate subtitles after opening',
              'Создать субтитры после открытия',
            ),
            value: _generateSubtitles,
            onChanged: (value) => setState(() => _generateSubtitles = value),
          ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _numberField(
              _tr('Margin %', 'Отступ %'),
              (layout.padding * 100).toStringAsFixed(1),
              (value) {
                final margin = double.tryParse(value.replaceAll(',', '.'));
                if (margin != null && margin.isFinite) {
                  _changeLayout(
                    layout.copyWith(padding: (margin / 100).clamp(0.0, 0.15)),
                  );
                }
              },
              decimal: true,
              width: 110,
            ),
            _numberField(
              _tr('Background #RRGGBB', 'Цвет фона #RRGGBB'),
              '#${(layout.backgroundArgb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}',
              (value) {
                final hex = value.trim().replaceFirst('#', '');
                final color = hex.length == 6
                    ? int.tryParse(hex, radix: 16)
                    : null;
                if (color != null && color >= 0) {
                  _changeLayout(
                    layout.copyWith(backgroundArgb: color | 0xFF000000),
                  );
                }
              },
              width: 165,
            ),
          ],
        ),
      ],
    );
  }

  Widget _rangeControls() {
    final colors = VexumiColors.of(context);
    final nativeReady = (_resultEngine?.textureId ?? -1) >= 0;
    final markers = _source.isTimelineClip
        ? widget.original.markers
              .where(
                (marker) =>
                    marker.positionUs >= _source.clip.timelineStartUs &&
                    marker.positionUs < _source.clip.timelineEndUs,
              )
              .toList()
        : <TimelineMarker>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<int>(
          valueListenable: _playhead,
          builder: (context, time, _) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  label: _tr('Playhead', 'Плейхед'),
                  child: CupertinoSlider(
                    activeColor: colors.primary,
                    min: 0,
                    max: _duration.toDouble(),
                    value: time.toDouble(),
                    onChangeStart: (_) {
                      if (_playing) setState(_pause);
                    },
                    onChanged: (value) {
                      final time = _fps
                          .snapToFrameUs(value.round())
                          .clamp(0, _duration - 1);
                      _playhead.value = time;
                      _seekSource(time);
                      _resultEngine?.seekUs(
                        (time.clamp(_inUs, _lastFrame)) - _inUs,
                      );
                    },
                  ),
                ),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    IconButton(
                      tooltip: _playing
                          ? _tr('Pause', 'Пауза')
                          : _tr('Play range', 'Воспроизвести диапазон'),
                      color: colors.textPrimary,
                      icon: Icon(
                        _playing
                            ? FluentIcons.pause_20_filled
                            : FluentIcons.play_20_filled,
                      ),
                      onPressed: nativeReady ? _togglePlayback : null,
                    ),
                    Text(formatTimecode(time, _fps)),
                    FilterChip(
                      label: Text(_tr('Loop', 'Цикл')),
                      selected: _loop,
                      onSelected: (value) => setState(() => _loop = value),
                    ),
                    TextButton(
                      onPressed: () => _setRange(start: time),
                      child: const Text('Set In'),
                    ),
                    TextButton(
                      onPressed: () => _setRange(end: time),
                      child: const Text('Set Out'),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 4),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            _numberField(
              _tr('In frame', 'Кадр входа'),
              _fps.usToFrame(_inUs).toString(),
              (value) {
                final frame = int.tryParse(value);
                if (frame != null) {
                  _setRange(
                    start: _fps.frameToUs(
                      frame.clamp(0, _fps.usToFrame(_duration)),
                    ),
                  );
                }
              },
            ),
            _numberField(
              _tr('Out frame', 'Кадр выхода'),
              _fps.usToFrame(_outUs).toString(),
              (value) {
                final frame = int.tryParse(value);
                if (frame != null) {
                  _setRange(
                    end: _fps.frameToUs(
                      frame.clamp(0, _fps.usToFrame(_duration)),
                    ),
                  );
                }
              },
            ),
            if (markers.isNotEmpty)
              PopupMenuButton<TimelineMarker>(
                tooltip: _tr('Jump to marker', 'Перейти к маркеру'),
                icon: const Icon(FluentIcons.flag_20_regular),
                onSelected: (marker) {
                  final time = _fps
                      .snapToFrameUs(
                        marker.positionUs - _source.clip.timelineStartUs,
                      )
                      .clamp(0, _duration - 1);
                  _playhead.value = time;
                  _seekSource(time);
                  _resultEngine?.seekUs(time.clamp(_inUs, _lastFrame) - _inUs);
                },
                itemBuilder: (_) => [
                  for (final marker in markers)
                    PopupMenuItem(
                      value: marker,
                      child: Text(
                        marker.label.isEmpty
                            ? formatTimecode(marker.positionUs, _fps)
                            : marker.label,
                      ),
                    ),
                ],
              ),
          ],
        ),
      ],
    );
  }

  Widget _preview(bool result) {
    final engine = result ? _resultEngine : _sourceEngine;
    final texture = engine?.textureId ?? -1;
    final layout = _composition.layout;
    final thumbnail = _source.asset.thumbnailPath;
    final display = texture >= 0
        ? Texture(textureId: texture)
        : !result && thumbnail != null
        ? Image.file(
            File(thumbnail),
            fit: BoxFit.contain,
            cacheWidth: 720,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          )
        : Center(
            child: Text(
              _tr('Preview unavailable', 'Предпросмотр недоступен'),
              textAlign: TextAlign.center,
            ),
          );
    return VerticalRegionPreview(
      title: result
          ? _tr('Output preview', 'Предпросмотр результата')
          : _tr('Source video', 'Исходное видео'),
      frameSize: result ? _output : _source.orientedSize,
      frame: display,
      main: result ? layout.main : _composition.main,
      webcam: !layout.showWebcam
          ? null
          : result
          ? layout.webcam
          : _composition.webcam,
      editWebcam: _editWebcam,
      lockAspect: _lockAspect,
      showRegions: result == _placementMode,
      safeZones: result && _safeZones,
      onStart: () => _dragStart = _composition,
      onChanged: (rect) => _dragRegion(rect, placement: result),
      onEnd: _endDrag,
      onCancel: () => _endDrag(cancel: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(settingsProvider.select((state) => state.language));
    final aiOff = ref.watch(
      settingsProvider.select((state) => state.aiDisabled),
    );
    final hasVisionProvider =
        !aiOff &&
        ref.watch(vexumiAiProvider.select((state) => state.providerKind)) ==
            AiProviderKind.openAiCompatible;
    final colors = VexumiColors.of(context);
    final enabled = _sources.isNotEmpty && !_working;
    return PopScope(
      canPop: !_working,
      child: Dialog.fullscreen(
        backgroundColor: colors.surface,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Vertical Video Studio',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: _tr('Choose source file', 'Выбрать исходный файл'),
                    onPressed: _working ? null : _chooseSourceFile,
                    color: colors.textPrimary,
                    icon: const Icon(FluentIcons.folder_open_20_regular),
                  ),
                  if (_sources.isNotEmpty) ...[
                    IconButton(
                      tooltip: _tr(
                        'Undo layout change',
                        'Отменить изменение компоновки',
                      ),
                      onPressed: _undo.isEmpty
                          ? null
                          : () => _historyStep(_undo, _redo),
                      color: colors.textPrimary,
                      icon: const Icon(FluentIcons.arrow_undo_20_regular),
                    ),
                    IconButton(
                      tooltip: _tr(
                        'Redo layout change',
                        'Повторить изменение компоновки',
                      ),
                      onPressed: _redo.isEmpty
                          ? null
                          : () => _historyStep(_redo, _undo),
                      color: colors.textPrimary,
                      icon: const Icon(FluentIcons.arrow_redo_20_regular),
                    ),
                  ],
                  IconButton(
                    tooltip: _tr('Close', 'Закрыть'),
                    onPressed: _working ? null : () => Navigator.pop(context),
                    color: colors.textPrimary,
                    icon: const Icon(FluentIcons.dismiss_20_regular),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (_sources.isEmpty)
                Expanded(
                  child: Center(
                    child: OutlinedButton(
                      onPressed: _working ? null : _chooseSourceFile,
                      child: Text(
                        _tr('Choose a source video', 'Выбрать исходное видео'),
                      ),
                    ),
                  ),
                )
              else
                Expanded(
                  child: AbsorbPointer(
                    absorbing: _working,
                    child: SingleChildScrollView(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final previews = Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              DropdownButtonFormField<int>(
                                key: ValueKey((_sourceIndex, _sources.length)),
                                initialValue: _sourceIndex,
                                isExpanded: true,
                                decoration: InputDecoration(
                                  labelText: _tr(
                                    'Video source',
                                    'Источник видео',
                                  ),
                                ),
                                items: [
                                  for (var i = 0; i < _sources.length; i++)
                                    DropdownMenuItem(
                                      value: i,
                                      child: Text(
                                        '${_sources[i].clip.name} · ${_sources[i].isTimelineClip ? _tr('Timeline', 'Таймлайн') : _tr('Media', 'Медиа')}',
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                ],
                                onChanged: (index) {
                                  if (index == null || index == _sourceIndex) {
                                    return;
                                  }
                                  setState(() {
                                    _sourceIndex = index;
                                    _resetSource();
                                  });
                                },
                              ),
                              const SizedBox(height: 10),
                              if (constraints.maxWidth >= 680)
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(child: _preview(false)),
                                    const SizedBox(width: 10),
                                    Expanded(child: _preview(true)),
                                  ],
                                )
                              else ...[
                                _preview(false),
                                const SizedBox(height: 10),
                                _preview(true),
                              ],
                              const SizedBox(height: 8),
                              _rangeControls(),
                            ],
                          );
                          if (constraints.maxWidth < 930) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                previews,
                                const SizedBox(height: 16),
                                _layoutSettings(
                                  hasVisionProvider: hasVisionProvider,
                                ),
                              ],
                            );
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: previews),
                              const SizedBox(width: 16),
                              SizedBox(
                                width: 310,
                                child: _layoutSettings(
                                  hasVisionProvider: hasVisionProvider,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              if (_error case final error?)
                Text(error, style: TextStyle(color: colors.danger)),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 6,
                children: [
                  TextButton(
                    onPressed: _working ? null : () => Navigator.pop(context),
                    child: Text(_tr('Cancel', 'Отмена')),
                  ),
                  OutlinedButton(
                    onPressed: enabled ? () => _export(publish: false) : null,
                    child: Text(_tr('Export video', 'Экспорт видео')),
                  ),
                  OutlinedButton(
                    onPressed: enabled ? () => _export(publish: true) : null,
                    child: Text(
                      _tr('Export & publish', 'Экспорт и публикация'),
                    ),
                  ),
                  FilledButton(
                    onPressed: enabled ? _continueEditing : null,
                    child: Text(_tr('Continue editing', 'Продолжить монтаж')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _cameraDetection?.cancel();
    _geometryTimer?.cancel();
    _previewTimer?.cancel();
    _sourceEngine?.dispose();
    _resultEngine?.dispose();
    _playhead.dispose();
    super.dispose();
  }
}
