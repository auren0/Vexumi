import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/clip.dart';
import '../../../native/engine_controller.dart';
import '../../../state/app_services_provider.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/audio_volume_control.dart';
import '../common/vexumi_controls.dart';

class VideoPreviewPane extends ConsumerStatefulWidget {
  const VideoPreviewPane({super.key});

  @override
  ConsumerState<VideoPreviewPane> createState() => _VideoPreviewPaneState();
}

class _VideoPreviewPaneState extends ConsumerState<VideoPreviewPane> {
  /// How close to the centre, in screen pixels, a dragged clip sticks to it.
  static const double _snapDistancePx = 8;

  TimelineClip? _dragInitialClip;
  TimelineClip? _dragCurrentClip;

  /// Where the pointer has put the clip, before snapping; snapping the stored
  /// position itself would never let go of the centre.
  double _dragRawX = 0;
  double _dragRawY = 0;

  /// Which axes are stuck at 0 right now (guide lines).
  bool _snapX = false;
  bool _snapY = false;
  bool _dragKeyHandlerAttached = false;

  void _attachDragKeyHandler() {
    if (_dragKeyHandlerAttached) return;
    _dragKeyHandlerAttached = true;
    HardwareKeyboard.instance.addHandler(_onDragKeyEvent);
  }

  void _detachDragKeyHandler() {
    if (!_dragKeyHandlerAttached) return;
    _dragKeyHandlerAttached = false;
    HardwareKeyboard.instance.removeHandler(_onDragKeyEvent);
  }

  bool _onDragKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        _dragInitialClip != null) {
      _cancelClipDrag();
      return true;
    }
    return false;
  }

  void _startClipDrag() {
    final selectedId = ref.read(playbackProvider).selectedClipId;
    final clip = ref.read(projectProvider).project.clipById(selectedId);
    if (clip == null || clip.kind == ClipKind.audio) return;
    if (!ref.read(projectProvider.notifier).beginPreviewDrag(clip.id)) return;
    _dragInitialClip = clip;
    _dragCurrentClip = clip;
    _dragRawX = clip.transform.posX;
    _dragRawY = clip.transform.posY;
    _attachDragKeyHandler();
  }

  void _dragClipTo(DragUpdateDetails details, Size size) {
    final cur = _dragCurrentClip;
    if (cur == null || size.width <= 0 || size.height <= 0) return;
    _dragRawX = (_dragRawX + details.delta.dx * 2.0 / size.width)
        .clamp(-1.5, 1.5);
    _dragRawY = (_dragRawY + details.delta.dy * 2.0 / size.height)
        .clamp(-1.5, 1.5);
    final free = HardwareKeyboard.instance.isAltPressed;
    // A keyframed axis does not follow the drag, so it has nothing to snap.
    final snapX =
        !free &&
        !cur.transform.posXTrack.isActive &&
        _dragRawX.abs() <= _snapDistancePx * 2.0 / size.width;
    final snapY =
        !free &&
        !cur.transform.posYTrack.isActive &&
        _dragRawY.abs() <= _snapDistancePx * 2.0 / size.height;
    final next = cur.copyWith(
      transform: cur.transform.copyWith(
        posX: snapX ? 0.0 : _dragRawX,
        posY: snapY ? 0.0 : _dragRawY,
      ),
    );
    _dragCurrentClip = next;
    ref.read(projectProvider.notifier).updatePreviewDrag(next);
    if (snapX != _snapX || snapY != _snapY) {
      setState(() {
        _snapX = snapX;
        _snapY = snapY;
      });
    }
  }

  void _endClipDrag() {
    _detachDragKeyHandler();
    final before = _dragInitialClip;
    _dragInitialClip = null;
    _dragCurrentClip = null;
    if (before != null) {
      ref
          .read(projectProvider.notifier)
          .commitPreviewDrag(description: 'Reposition clip');
    }
    if (_snapX || _snapY) {
      setState(() {
        _snapX = false;
        _snapY = false;
      });
    }
  }

  void _cancelClipDrag() {
    _detachDragKeyHandler();
    final before = _dragInitialClip;
    _dragInitialClip = null;
    _dragCurrentClip = null;
    if (before != null) {
      ref.read(projectProvider.notifier).cancelPreviewDrag();
    }
    if (_snapX || _snapY) {
      setState(() {
        _snapX = false;
        _snapY = false;
      });
    }
  }

  @override
  void dispose() {
    _detachDragKeyHandler();
    if (_dragInitialClip != null) {
      _dragInitialClip = null;
      _dragCurrentClip = null;
      ref.read(projectProvider.notifier).cancelPreviewDrag();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final engine = ref.watch(engineControllerProvider);
    final project = ref
        .watch(projectProvider
            .select(ref.read(projectProvider.notifier).settledState))
        .project;
    final playbackUi = ref.watch(playbackProvider.select(
      (p) => (
        selectedClipId: p.selectedClipId,
        isPlaying: p.isPlaying,
        isFullscreen: p.isFullscreen,
      ),
    ));
    final playbackNotifier = ref.read(playbackProvider.notifier);
    final previewSettings = ref.watch(settingsProvider.select(
      (s) => (language: s.language, previewQuality: s.previewQuality),
    ));
    final s = AppStrings(previewSettings.language);
    final selectedClip = project.clipById(playbackUi.selectedClipId);

    return _ThemedPreviewBackground(
      child: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: AspectRatio(
                      aspectRatio: project.aspectRatio,
                      child: LayoutBuilder(
                        builder: (ctx, constraints) {
                          return GestureDetector(
                            onPanStart: (_) => _startClipDrag(),
                            onPanUpdate: (details) =>
                                _dragClipTo(details, constraints.biggest),
                            onPanEnd: (_) => _endClipDrag(),
                            onPanCancel: _endClipDrag,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                const Positioned.fill(
                                  child: RepaintBoundary(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.all(
                                            Radius.circular(6)),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Color(0x4D000000),
                                            blurRadius: 16,
                                            offset: Offset(0, 6),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                _ThemedPreviewFrame(
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      RepaintBoundary(
                                        child: engine.textureId >= 0
                                            ? Texture(
                                                textureId: engine.textureId,
                                                filterQuality:
                                                    FilterQuality.medium,
                                              )
                                            : _HeadlessPreviewFallback(
                                                clipCount: project.clips.length,
                                                selectedClip: selectedClip,
                                              ),
                                      ),
                                      if (_snapX)
                                        Center(
                                          key: const ValueKey('snap-guide-x'),
                                          child: IgnorePointer(
                                            child: Builder(
                                              builder: (ctx) => Container(
                                                width: 1,
                                                color: VexumiColors.of(ctx)
                                                    .primary,
                                              ),
                                            ),
                                          ),
                                        ),
                                      if (_snapY)
                                        Center(
                                          key: const ValueKey('snap-guide-y'),
                                          child: IgnorePointer(
                                            child: Builder(
                                              builder: (ctx) => Container(
                                                height: 1,
                                                color: VexumiColors.of(ctx)
                                                    .primary,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
                const _LiveProfilerOverlay(),
              ],
            ),
          ),
          _TransportBar(
            projectDurationUs: project.totalDurationUs,
            fps: project.fps,
            isPlaying: playbackUi.isPlaying,
            isFullscreen: playbackUi.isFullscreen,
            playheadListenable: playbackNotifier.playheadUs,
            quality: previewSettings.previewQuality,
            strings: s,
            onJumpStart: () => playbackNotifier.seekUs(0),
            onStepBack: () =>
                playbackNotifier.stepFrame(-1, project.fps.frameDurationUs),
            onTogglePlay: playbackNotifier.togglePlayPause,
            onStepForward: () =>
                playbackNotifier.stepFrame(1, project.fps.frameDurationUs),
            onJumpEnd: () => playbackNotifier.seekUs(project.totalDurationUs),
            onQualityChanged: (q) {
              ref.read(settingsProvider.notifier).setPreviewQuality(q);
              ref.read(projectProvider.notifier).syncPreviewSize();
            },
            onToggleFullscreen: playbackNotifier.toggleFullscreen,
          ),
        ],
      ),
    );
  }
}

class _ThemedPreviewBackground extends StatelessWidget {
  const _ThemedPreviewBackground({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: VexumiColors.of(context).background,
      child: child,
    );
  }
}

class _ThemedPreviewFrame extends StatelessWidget {
  const _ThemedPreviewFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: VexumiColors.of(context).border,
          width: 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _HeadlessPreviewFallback extends StatelessWidget {
  const _HeadlessPreviewFallback({
    required this.clipCount,
    required this.selectedClip,
  });

  final int clipCount;
  final TimelineClip? selectedClip;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(FluentIcons.play_circle_24_regular,
              size: 42, color: Colors.white54),
          const SizedBox(height: 8),
          Text(
            selectedClip?.textData?.content ??
                'Preview Surface ($clipCount clips)',
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ],
      ),
    );
  }
}

class _LiveProfilerOverlay extends ConsumerWidget {
  const _LiveProfilerOverlay();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final show = ref.watch(settingsProvider.select((s) => s.showProfiler));
    if (!show) return const SizedBox.shrink();
    final snapshot = ref.watch(playbackProvider.select((p) => p.profiler));
    return Positioned(
      top: 12,
      left: 12,
      child: RepaintBoundary(
        child: _ProfilerOverlay(snapshot: snapshot),
      ),
    );
  }
}

class _ProfilerOverlay extends StatelessWidget {
  const _ProfilerOverlay({required this.snapshot});

  final EnginePlaybackSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final fontFamily = Theme.of(context).textTheme.bodyMedium?.fontFamily;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.82),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.border),
      ),
      child: DefaultTextStyle(
        style: TextStyle(
          fontFamily: fontFamily,
          fontSize: 11,
          color: c.primary,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('GPU Surface: ${snapshot.gpuAccelerated ? "D3D11" : "CPU"}'),
            Text('HW Decode: ${snapshot.hwDecodeActive ? "D3D11VA" : "SW"}'),
            Text('Preview: ${snapshot.previewWidth}x${snapshot.previewHeight}'),
            Text(
                'Frame time: ${(snapshot.lastCompositeUs / 1000.0).toStringAsFixed(2)} ms'),
            Text(
                'Seek latency: ${(snapshot.lastSeekLatencyUs / 1000.0).toStringAsFixed(2)} ms'
                '${snapshot.isSeeking ? " (pending)" : ""}'),
            Text(
                'Seeks: ${snapshot.seekCompleted}/${snapshot.seekRequests}'
                ' • stale: ${snapshot.staleFramesDropped}'),
            Text('Rendered frames: ${snapshot.framesRendered}'
                ' • dropped: ${snapshot.droppedFrames}'),
            Text('Texture recreations: ${snapshot.textureRecreations}'),
          ],
        ),
      ),
    );
  }
}

class _TransportBar extends StatelessWidget {
  const _TransportBar({
    required this.projectDurationUs,
    required this.fps,
    required this.isPlaying,
    required this.isFullscreen,
    required this.playheadListenable,
    required this.quality,
    required this.strings,
    required this.onJumpStart,
    required this.onStepBack,
    required this.onTogglePlay,
    required this.onStepForward,
    required this.onJumpEnd,
    required this.onQualityChanged,
    required this.onToggleFullscreen,
  });

  final int projectDurationUs;
  final FrameRate fps;
  final bool isPlaying;
  final bool isFullscreen;
  final ValueNotifier<int> playheadListenable;
  final PreviewQuality quality;
  final AppStrings strings;
  final VoidCallback onJumpStart;
  final VoidCallback onStepBack;
  final VoidCallback onTogglePlay;
  final VoidCallback onStepForward;
  final VoidCallback onJumpEnd;
  final ValueChanged<PreviewQuality> onQualityChanged;
  final VoidCallback onToggleFullscreen;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final fontFamily = Theme.of(context).textTheme.bodyMedium?.fontFamily;
    return Material(
      color: c.surface,
      animationDuration: Duration.zero,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: c.borderSubtle),
            bottom: BorderSide(color: c.border),
          ),
        ),
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            // The full transport row (timecode + 5 buttons + quality +
            // fullscreen) needs a bit more room; below this width it would
            // overflow. The compact variant scrolls horizontally instead.
            final compact = constraints.maxWidth < 860;
            final timecodeWidget = _TimecodeDisplay(
              playheadListenable: playheadListenable,
              projectDurationUs: projectDurationUs,
              fps: fps,
              fontFamily: fontFamily,
              fontSize: compact ? 11 : 12,
              color: c.textPrimary,
            );

            final btnConstraints = compact
                ? const BoxConstraints.tightFor(width: 30, height: 30)
                : null;
            final btnPadding = compact ? EdgeInsets.zero : null;

            final transportControls = <Widget>[
              IconButton(
                tooltip: 'Start',
                constraints: btnConstraints,
                padding: btnPadding,
                icon: Icon(FluentIcons.previous_20_regular,
                    size: compact ? 17 : 18),
                onPressed: onJumpStart,
              ),
              IconButton(
                tooltip: '-1 Frame (←)',
                constraints: btnConstraints,
                padding: btnPadding,
                icon: Icon(FluentIcons.chevron_left_20_regular,
                    size: compact ? 18 : 20),
                onPressed: onStepBack,
              ),
              Material(
                color: c.primary,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: IconButton(
                  constraints: BoxConstraints.tightFor(
                    width: compact ? 30 : 34,
                    height: compact ? 30 : 34,
                  ),
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                    shape: const CircleBorder(),
                    foregroundColor: c.onPrimary,
                    hoverColor: c.selectedHoverOverlay,
                    highlightColor: c.selectedPressedOverlay,
                    overlayColor: c.selectedHoverOverlay,
                  ),
                  tooltip: 'Play / Pause (Space)',
                  icon: Icon(
                    isPlaying
                        ? FluentIcons.pause_20_filled
                        : FluentIcons.play_20_filled,
                    size: compact ? 17 : 19,
                    color: c.onPrimary,
                  ),
                  onPressed: onTogglePlay,
                ),
              ),
              IconButton(
                tooltip: '+1 Frame (→)',
                constraints: btnConstraints,
                padding: btnPadding,
                icon: Icon(FluentIcons.chevron_right_20_regular,
                    size: compact ? 18 : 20),
                onPressed: onStepForward,
              ),
              IconButton(
                tooltip: 'End',
                constraints: btnConstraints,
                padding: btnPadding,
                icon:
                    Icon(FluentIcons.next_20_regular, size: compact ? 17 : 18),
                onPressed: onJumpEnd,
              ),
              _MonitorVolumeButton(compact: compact, strings: strings),
            ];

            final qualityDropdown = VexumiDropdown<PreviewQuality>(
              value: quality,
              outlined: false,
              height: compact ? 30 : 32,
              isDense: true,
              borderRadius: VexumiSpacing.radiusSm,
              padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 8),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontSize: 12,
                    color: c.textSecondary,
                  ),
              selectedItemBuilder: compact
                  ? (_) => PreviewQuality.values
                      .map((q) => Center(child: Text(q.label)))
                      .toList()
                  : null,
              items: PreviewQuality.values
                  .map((q) => DropdownMenuItem(
                        value: q,
                        child: Text('${strings.previewQuality}: ${q.label}'),
                      ))
                  .toList(),
              onChanged: (q) {
                if (q != null) onQualityChanged(q);
              },
            );

            final fullscreenButton = IconButton(
              tooltip: strings.fullscreen,
              constraints: btnConstraints,
              padding: btnPadding,
              icon: Icon(
                isFullscreen
                    ? FluentIcons.full_screen_minimize_20_regular
                    : FluentIcons.full_screen_maximize_20_regular,
                size: compact ? 18 : 19,
              ),
              onPressed: onToggleFullscreen,
            );

            if (!compact) {
              return Row(
                children: [
                  timecodeWidget,
                  const Spacer(),
                  RepaintBoundary(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: transportControls,
                    ),
                  ),
                  const Spacer(),
                  qualityDropdown,
                  fullscreenButton,
                ],
              );
            }

            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: constraints.maxWidth),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    timecodeWidget,
                    const SizedBox(width: 8),
                    RepaintBoundary(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: transportControls,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [qualityDropdown, fullscreenButton],
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Timecode readout with tabular figures and fixed width computed from the
/// widest digit in the active font, isolated inside a [RepaintBoundary] so
/// playback ticks never shift transport controls or repaint adjacent buttons.
class _TimecodeDisplay extends StatelessWidget {
  const _TimecodeDisplay({
    required this.playheadListenable,
    required this.projectDurationUs,
    required this.fps,
    required this.fontFamily,
    required this.fontSize,
    required this.color,
  });

  final ValueNotifier<int> playheadListenable;
  final int projectDurationUs;
  final FrameRate fps;
  final String? fontFamily;
  final double fontSize;
  final Color color;

  static final Map<(String?, double, int, double), double> _widthCache =
      <(String?, double, int, double), double>{};

  static double _fixedWidthFor({
    required String? fontFamily,
    required double fontSize,
    required String totalStr,
    required TextScaler textScaler,
    required TextDirection textDirection,
  }) {
    final scaleKey = textScaler.scale(1.0);
    final key = (fontFamily, fontSize, totalStr.length, scaleKey);
    final cached = _widthCache[key];
    if (cached != null) return cached;

    final baseStyle = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    // Measure every digit template (0..9) so the box width is guaranteed to fit
    // any timecode without wrapping or shifting even on fonts lacking `tnum`.
    var maxWidth = 0.0;
    for (var d = 0; d <= 9; d++) {
      final ch = '$d';
      final sampleHalf = totalStr.replaceAll(RegExp(r'\d'), ch);
      final sample = '$sampleHalf / $sampleHalf';
      final tp = TextPainter(
        text: TextSpan(text: sample, style: baseStyle),
        maxLines: 1,
        textDirection: textDirection,
        textScaler: textScaler,
      )..layout();
      if (tp.width > maxWidth) {
        maxWidth = tp.width;
      }
      tp.dispose();
    }
    final width = maxWidth.ceilToDouble() + 1.0;
    _widthCache[key] = width;
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final totalStr = formatTimecode(projectDurationUs, fps);
    final fixedWidth = _fixedWidthFor(
      fontFamily: fontFamily,
      fontSize: fontSize,
      totalStr: totalStr,
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    );
    final style = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      color: color,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return RepaintBoundary(
      child: SizedBox(
        key: const ValueKey('transport-timecode'),
        width: fixedWidth,
        child: ValueListenableBuilder<int>(
          valueListenable: playheadListenable,
          builder: (_, posUs, _) {
            return Text(
              '${formatTimecode(posUs, fps)} / $totalStr',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.visible,
              style: style,
            );
          },
        ),
      ),
    );
  }
}

class _MonitorVolumeButton extends ConsumerWidget {
  const _MonitorVolumeButton({required this.compact, required this.strings});

  final bool compact;
  final AppStrings strings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final audio = ref.watch(settingsProvider.select(
      (value) => (value.monitorVolume, value.monitorMuted),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    return MenuAnchor(
      menuChildren: [
        SizedBox(
          width: 270,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: AudioVolumeControl(
              strings: strings,
              label: strings.monitorVolume,
              volume: audio.$1,
              muted: audio.$2,
              onPreview: notifier.previewMonitorVolume,
              onCommit: notifier.setMonitorVolume,
              onMute: notifier.setMonitorMuted,
            ),
          ),
        ),
      ],
      builder: (context, controller, child) => IconButton(
        tooltip: strings.monitorVolume,
        padding: compact ? EdgeInsets.zero : null,
        constraints: compact
            ? const BoxConstraints.tightFor(width: 30, height: 30) : null,
        icon: Icon(audio.$2 || audio.$1 == 0 ? Icons.volume_off : Icons.volume_up,
            size: compact ? 17 : 20),
        onPressed: () => controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}
