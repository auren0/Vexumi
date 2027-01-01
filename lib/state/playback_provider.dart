import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../native/engine_controller.dart';
import 'app_services_provider.dart';
import 'settings_provider.dart';

/// Active editing tool on the timeline toolbar.
enum TimelineEditTool {
  select,
  slip,
  slide,
  roll,
}

@immutable
class PlaybackUiState {
  PlaybackUiState({
    this.isPlaying = false,
    this.isFullscreen = false,
    String? selectedClipId,
    Set<String>? selectedClipIds,
    Set<String>? selectedTrackIds,
    String? primaryClipId,
    this.anchorClipId,
    this.anchorTrackId,
    this.timelineFocused = false,
    this.zoomPxPerSec = 90.0,
    this.editTool = TimelineEditTool.select,
    this.profiler = const EnginePlaybackSnapshot(),
  })  : selectedClipIds = selectedClipIds ??
            (selectedClipId != null ? {selectedClipId} : const <String>{}),
        primaryClipId = primaryClipId ?? selectedClipId,
        selectedTrackIds = selectedTrackIds ?? const <String>{};

  final bool isPlaying;
  final bool isFullscreen;
  final Set<String> selectedClipIds;
  final Set<String> selectedTrackIds;
  final String? primaryClipId;
  final String? anchorClipId;
  final String? anchorTrackId;
  final bool timelineFocused;
  final double zoomPxPerSec;
  final TimelineEditTool editTool;
  final EnginePlaybackSnapshot profiler;

  /// Primary selected clip used by the inspector.
  String? get selectedClipId =>
      primaryClipId ?? (selectedClipIds.isEmpty ? null : selectedClipIds.first);

  bool get hasClipSelection => selectedClipIds.isNotEmpty;
  bool get hasTrackSelection => selectedTrackIds.isNotEmpty;

  PlaybackUiState copyWith({
    bool? isPlaying,
    bool? isFullscreen,
    String? selectedClipId,
    Set<String>? selectedClipIds,
    Set<String>? selectedTrackIds,
    String? primaryClipId,
    String? anchorClipId,
    String? anchorTrackId,
    bool? timelineFocused,
    bool clearSelection = false,
    bool clearClipAnchor = false,
    bool clearTrackAnchor = false,
    double? zoomPxPerSec,
    TimelineEditTool? editTool,
    EnginePlaybackSnapshot? profiler,
  }) {
    final nextClipIds = clearSelection
        ? <String>{}
        : (selectedClipIds ??
            (selectedClipId != null
                ? <String>{selectedClipId}
                : this.selectedClipIds));
    final nextPrimary = clearSelection
        ? null
        : (primaryClipId ??
            selectedClipId ??
            (nextClipIds.contains(this.primaryClipId)
                ? this.primaryClipId
                : (nextClipIds.isEmpty ? null : nextClipIds.first)));
    return PlaybackUiState(
      isPlaying: isPlaying ?? this.isPlaying,
      isFullscreen: isFullscreen ?? this.isFullscreen,
      selectedClipIds: nextClipIds,
      selectedTrackIds:
          clearSelection ? const {} : (selectedTrackIds ?? this.selectedTrackIds),
      primaryClipId: nextPrimary,
      anchorClipId: clearSelection || clearClipAnchor
          ? null
          : (anchorClipId ?? this.anchorClipId),
      anchorTrackId: clearSelection || clearTrackAnchor
          ? null
          : (anchorTrackId ?? this.anchorTrackId),
      timelineFocused: timelineFocused ?? this.timelineFocused,
      zoomPxPerSec: zoomPxPerSec ?? this.zoomPxPerSec,
      editTool: editTool ?? this.editTool,
      profiler: profiler ?? this.profiler,
    );
  }
}

class PlaybackNotifier extends Notifier<PlaybackUiState> {
  /// Isolated ValueNotifier so playback ticks only repaint playhead & timecode.
  final ValueNotifier<int> playheadUs = ValueNotifier<int>(0);
  Ticker? _playbackTicker;
  Timer? _pollTimer;
  int? _highRefreshFrameCallbackId;
  bool _highRefreshVsyncActive = false;
  EnginePlaybackSnapshot? _pendingHighRefreshSnap;
  int _lastProfilerUpdateUs = 0;
  final Stopwatch _profilerClock = Stopwatch();
  int? _seekFrameCallbackId;
  int? _pendingSeekUs;
  int? _lastDispatchedSeekUs;

  @visibleForTesting
  int debugEngineSeekCount = 0;

  @visibleForTesting
  double? debugDisplayRefreshRateOverride;

  @visibleForTesting
  bool get isUsingVsyncTicker =>
      (_playbackTicker?.isActive ?? false) || _highRefreshVsyncActive;

  @visibleForTesting
  bool get isDemandGatedHighRefresh => _highRefreshVsyncActive;

  @override
  PlaybackUiState build() {
    ref.onDispose(() {
      _cancelSeekFrameCallback();
      _stopPolling();
      playheadUs.dispose();
    });
    return PlaybackUiState();
  }

  SchedulerBinding? _tryScheduler() {
    try {
      return SchedulerBinding.instance;
    } catch (_) {
      return null;
    }
  }

  void _cancelSeekFrameCallback() {
    final id = _seekFrameCallbackId;
    _seekFrameCallbackId = null;
    if (id != null) {
      _tryScheduler()?.cancelFrameCallbackWithId(id);
    }
  }

  void _dispatchEngineSeek(int targetUs) {
    _lastDispatchedSeekUs = targetUs;
    debugEngineSeekCount++;
    ref.read(engineControllerProvider).seekUs(targetUs);
  }

  void selectClip(String? clipId) {
    if (clipId == null) {
      state = state.copyWith(clearSelection: true);
    } else {
      state = state.copyWith(
        selectedClipIds: {clipId},
        selectedTrackIds: const {},
        primaryClipId: clipId,
        anchorClipId: clipId,
        clearTrackAnchor: true,
      );
    }
  }

  /// Ctrl+click: add/remove a single clip while keeping the rest.
  void toggleClipSelection(String clipId) {
    final next = Set<String>.from(state.selectedClipIds);
    if (!next.add(clipId)) {
      next.remove(clipId);
    }
    state = state.copyWith(
      selectedClipIds: next,
      primaryClipId: next.contains(clipId)
          ? clipId
          : (next.isEmpty ? null : next.first),
      anchorClipId: clipId,
      selectedTrackIds: const {},
      clearTrackAnchor: true,
    );
  }

  /// Shift+click: select the inclusive range between the anchor and [clipId]
  /// using the supplied timeline order (track order, then start time).
  void selectClipRange(String clipId, List<String> orderedClipIds) {
    final anchor = state.anchorClipId;
    if (anchor == null || !orderedClipIds.contains(anchor)) {
      selectClip(clipId);
      return;
    }
    final a = orderedClipIds.indexOf(anchor);
    final b = orderedClipIds.indexOf(clipId);
    if (b < 0) return;
    final lo = a < b ? a : b;
    final hi = a < b ? b : a;
    state = state.copyWith(
      selectedClipIds: orderedClipIds.sublist(lo, hi + 1).toSet(),
      primaryClipId: clipId,
      anchorClipId: anchor,
      selectedTrackIds: const {},
      clearTrackAnchor: true,
    );
  }

  void selectAllClips(List<String> clipIds) {
    state = state.copyWith(
      selectedClipIds: clipIds.toSet(),
      primaryClipId: clipIds.isEmpty ? null : clipIds.first,
      anchorClipId: clipIds.isEmpty ? null : clipIds.first,
      selectedTrackIds: const {},
      clearTrackAnchor: true,
    );
  }

  void selectTrack(String? trackId) {
    if (trackId == null) {
      state = state.copyWith(selectedTrackIds: const {});
    } else {
      state = state.copyWith(
        selectedClipIds: const {},
        primaryClipId: null,
        anchorClipId: null,
        clearClipAnchor: true,
        selectedTrackIds: {trackId},
        anchorTrackId: trackId,
      );
    }
  }

  void toggleTrackSelection(String trackId) {
    final next = Set<String>.from(state.selectedTrackIds);
    if (!next.add(trackId)) next.remove(trackId);
    state = state.copyWith(
      selectedTrackIds: next,
      anchorTrackId: trackId,
      selectedClipIds: const {},
      primaryClipId: null,
      clearClipAnchor: true,
    );
  }

  void selectTrackRange(String trackId, List<String> orderedTrackIds) {
    final anchor = state.anchorTrackId;
    if (anchor == null || !orderedTrackIds.contains(anchor)) {
      selectTrack(trackId);
      return;
    }
    final a = orderedTrackIds.indexOf(anchor);
    final b = orderedTrackIds.indexOf(trackId);
    if (b < 0) return;
    final lo = a < b ? a : b;
    final hi = a < b ? b : a;
    state = state.copyWith(
      selectedTrackIds: orderedTrackIds.sublist(lo, hi + 1).toSet(),
      anchorTrackId: anchor,
      selectedClipIds: const {},
      primaryClipId: null,
      clearClipAnchor: true,
    );
  }

  void setTimelineFocused(bool focused) {
    if (state.timelineFocused == focused) return;
    state = state.copyWith(timelineFocused: focused);
  }

  void setZoom(double pxPerSec) {
    state = state.copyWith(zoomPxPerSec: pxPerSec.clamp(12.0, 600.0));
  }

  void setEditTool(TimelineEditTool tool) {
    if (state.editTool == tool) return;
    state = state.copyWith(editTool: tool);
  }

  void toggleFullscreen() {
    state = state.copyWith(isFullscreen: !state.isFullscreen);
  }

  void togglePlayPause() {
    if (state.isPlaying) {
      pause();
    } else {
      play();
    }
  }

  void play() {
    flushPendingSeek();
    final engine = ref.read(engineControllerProvider);
    engine.play();
    state = state.copyWith(isPlaying: true);
    _startPolling();
  }

  void pause() {
    flushPendingSeek();
    final engine = ref.read(engineControllerProvider);
    engine.pause();
    _stopPolling();
    final snap = engine.readPlaybackState();
    if (engine.isNativeReady) {
      playheadUs.value = snap.positionUs;
    }
    state = state.copyWith(isPlaying: false, profiler: snap);
  }

  /// Releases playback timers, pending seek callbacks, clip selection, and
  /// playhead position when closing or switching projects.
  void resetForProjectClose() {
    _pendingSeekUs = null;
    _lastDispatchedSeekUs = null;
    _cancelSeekFrameCallback();
    _stopPolling();
    playheadUs.value = 0;
    state = PlaybackUiState(
      zoomPxPerSec: state.zoomPxPerSec,
      editTool: TimelineEditTool.select,
    );
  }

  void seekUs(int targetUs, {bool immediate = false}) {
    final clamped = targetUs < 0 ? 0 : targetUs;
    // Keep scrubbing out of the Riverpod rebuild path: only the isolated
    // playhead notifier changes, so the timeline/preview widgets are not
    // rebuilt for every mouse move. Coalesce rapid pointer bursts to at most
    // one engine seek per UI frame (leading edge immediate, trailing on frame).
    playheadUs.value = clamped;
    if (immediate) {
      _pendingSeekUs = null;
      _cancelSeekFrameCallback();
      _dispatchEngineSeek(clamped);
      return;
    }
    final scheduler = _tryScheduler();
    if (scheduler == null) {
      _pendingSeekUs = null;
      _dispatchEngineSeek(clamped);
      return;
    }
    if (_seekFrameCallbackId == null) {
      _pendingSeekUs = null;
      _dispatchEngineSeek(clamped);
      _seekFrameCallbackId = scheduler.scheduleFrameCallback((_) {
        _seekFrameCallbackId = null;
        final pending = _pendingSeekUs;
        _pendingSeekUs = null;
        if (pending != null && pending != _lastDispatchedSeekUs) {
          _dispatchEngineSeek(pending);
        }
      });
      scheduler.ensureVisualUpdate();
    } else {
      _pendingSeekUs = clamped;
    }
  }

  /// Immediately dispatches any coalesced scrub target (e.g. on pointer release)
  /// so the final exact frame starts decoding with zero UI-frame delay.
  void flushPendingSeek() {
    final pending = _pendingSeekUs;
    _pendingSeekUs = null;
    _cancelSeekFrameCallback();
    if (pending != null && pending != _lastDispatchedSeekUs) {
      _dispatchEngineSeek(pending);
    }
  }

  void stepFrame(int deltaFrames, int frameDurationUs) {
    _pendingSeekUs = null;
    _cancelSeekFrameCallback();
    if (state.isPlaying) {
      pause();
    }
    final nextUs = (playheadUs.value + deltaFrames * frameDurationUs);
    final clamped = nextUs < 0 ? 0 : nextUs;
    playheadUs.value = clamped;
    final engine = ref.read(engineControllerProvider);
    if (engine.isNativeReady) {
      engine.stepFrame(deltaFrames);
      final snap = engine.readPlaybackState();
      playheadUs.value = snap.positionUs;
      state = state.copyWith(profiler: snap);
    }
  }

  void refreshProfiler() {
    final engine = ref.read(engineControllerProvider);
    if (engine.isNativeReady) {
      state = state.copyWith(profiler: engine.readPlaybackState());
    }
  }

  void _stopPolling() {
    _playbackTicker?.stop();
    _playbackTicker?.dispose();
    _playbackTicker = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _highRefreshVsyncActive = false;
    _pendingHighRefreshSnap = null;
    final cbId = _highRefreshFrameCallbackId;
    _highRefreshFrameCallbackId = null;
    if (cbId != null) {
      _tryScheduler()?.cancelFrameCallbackWithId(cbId);
    }
    _profilerClock.stop();
  }

  double _currentDisplayRefreshRate() {
    final override = debugDisplayRefreshRateOverride;
    if (override != null) return override;
    try {
      final displays = PlatformDispatcher.instance.displays;
      if (displays.isNotEmpty) {
        return displays.first.refreshRate;
      }
    } catch (_) {}
    return 60.0;
  }

  void _startPolling() {
    _stopPolling();
    _profilerClock
      ..reset()
      ..start();
    _lastProfilerUpdateUs = 0;
    if (_tryScheduler() != null) {
      if (_currentDisplayRefreshRate() > 90.0) {
        // High-refresh-rate displays (120–300 Hz): an unconditional Ticker
        // forces Flutter to rasterize and SwapBuffers on every display vsync
        // even when video positionUs has not changed, saturating ANGLE/DWM and
        // hurting 60 fps frame pacing. Poll atomic engine state cheaply and
        // schedule a vsync frame only when positionUs or playback state changes.
        _highRefreshVsyncActive = true;
        _pollTimer = Timer.periodic(
          const Duration(milliseconds: 3),
          (_) => _pollHighRefreshEnginePlayback(),
        );
      } else {
        // Drive playhead & timecode strictly on display vsync instead of a 24 ms timer.
        _playbackTicker = Ticker(_onPlaybackTick)..start();
      }
    } else {
      // Headless unit test fallback when no Flutter SchedulerBinding is bound.
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 16),
        (_) => _pollEnginePlayback(),
      );
    }
  }

  void _onPlaybackTick(Duration elapsed) {
    // Skip the synchronous frame-0 anchor tick so the engine has a frame to
    // enter playing state (and tests simulating playback via pump() aren't
    // immediately stopped before the first frame interval elapses).
    if (elapsed == Duration.zero) return;
    _pollEnginePlayback();
  }

  void _pollHighRefreshEnginePlayback() {
    if (!ref.mounted) {
      _stopPolling();
      return;
    }
    final engine = ref.read(engineControllerProvider);
    if (!engine.isNativeReady) return;
    final snap = engine.readPlaybackState();
    final needsPlayhead = playheadUs.value != snap.positionUs;
    final needsStop = !snap.isPlaying && state.isPlaying;
    final showProfiler = ref.read(settingsProvider).showProfiler;
    final needsProfiler = showProfiler &&
        (_profilerClock.elapsedMicroseconds - _lastProfilerUpdateUs >= 160000);
    if (!needsPlayhead && !needsStop && !needsProfiler) {
      return;
    }
    _pendingHighRefreshSnap = snap;
    if (_highRefreshFrameCallbackId != null) return;
    final scheduler = _tryScheduler();
    if (scheduler == null) {
      _pendingHighRefreshSnap = null;
      _commitPlaybackSnapshot(snap);
      return;
    }
    _highRefreshFrameCallbackId = scheduler.scheduleFrameCallback((_) {
      _highRefreshFrameCallbackId = null;
      final latest = _pendingHighRefreshSnap;
      _pendingHighRefreshSnap = null;
      if (latest != null && ref.mounted) {
        _commitPlaybackSnapshot(latest);
      }
    });
    scheduler.ensureVisualUpdate();
  }

  void _pollEnginePlayback() {
    if (!ref.mounted) {
      _stopPolling();
      return;
    }
    final engine = ref.read(engineControllerProvider);
    if (!engine.isNativeReady) return;
    _commitPlaybackSnapshot(engine.readPlaybackState());
  }

  void _commitPlaybackSnapshot(EnginePlaybackSnapshot snap) {
    if (playheadUs.value != snap.positionUs) {
      playheadUs.value = snap.positionUs;
    }
    if (!snap.isPlaying && state.isPlaying) {
      _stopPolling();
      state = state.copyWith(isPlaying: false, profiler: snap);
    } else if (ref.read(settingsProvider).showProfiler) {
      // Throttle diagnostic profiler overlay updates to ~6 Hz independent of vsync rate.
      final nowUs = _profilerClock.elapsedMicroseconds;
      if (nowUs - _lastProfilerUpdateUs >= 160000) {
        _lastProfilerUpdateUs = nowUs;
        state = state.copyWith(profiler: snap);
      }
    }
  }
}

final playbackProvider =
    NotifierProvider<PlaybackNotifier, PlaybackUiState>(PlaybackNotifier.new);
