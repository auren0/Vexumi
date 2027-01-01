import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import '../domain/models/effects.dart';
import '../domain/models/media_asset.dart';
import 'vexumi_ffi_bindings.dart';

@immutable
class EnginePlaybackSnapshot {
  const EnginePlaybackSnapshot({
    this.positionUs = 0,
    this.timelineDurationUs = 0,
    this.isPlaying = false,
    this.previewWidth = 1280,
    this.previewHeight = 720,
    this.gpuAccelerated = false,
    this.hwDecodeActive = false,
    this.isSeeking = false,
    this.lastCompositeUs = 0,
    this.lastDecodeUs = 0,
    this.framesRendered = 0,
    this.droppedFrames = 0,
    this.seekRequests = 0,
    this.seekCompleted = 0,
    this.staleFramesDropped = 0,
    this.lastSeekLatencyUs = 0,
    this.textureRecreations = 0,
  });

  final int positionUs;
  final int timelineDurationUs;
  final bool isPlaying;
  final int previewWidth;
  final int previewHeight;
  final bool gpuAccelerated;
  final bool hwDecodeActive;
  final bool isSeeking;
  final int lastCompositeUs;
  final int lastDecodeUs;
  final int framesRendered;
  final int droppedFrames;
  final int seekRequests;
  final int seekCompleted;
  final int staleFramesDropped;
  final int lastSeekLatencyUs;
  final int textureRecreations;
}

@immutable
class ProbedMediaResult {
  const ProbedMediaResult({
    required this.valid,
    required this.type,
    required this.durationUs,
    required this.width,
    required this.height,
    required this.fpsNum,
    required this.fpsDen,
    required this.hasVideo,
    required this.hasAudio,
    required this.audioSampleRate,
    required this.audioChannels,
    this.errorMessage = '',
  });

  final bool valid;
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
  final String errorMessage;
}

@immutable
class EngineExportProgress {
  const EngineExportProgress({
    this.state = 0,
    this.progress = 0,
    this.currentFrame = 0,
    this.totalFrames = 0,
    this.elapsedMs = 0,
    this.selectedEncoder = '',
    this.errorMessage = '',
  });

  final int state; // 0=idle, 1=running, 2=completed, 3=cancelled, 4=failed
  final double progress;
  final int currentFrame;
  final int totalFrames;
  final int elapsedMs;
  final String selectedEncoder;
  final String errorMessage;

  bool get isRunning => state == 1;
  bool get isCompleted => state == 2;
  bool get isCancelled => state == 3;
  bool get isFailed => state == 4;
}

class EngineController {
  EngineController({
    int initialWidth = 1280,
    int initialHeight = 720,
    int cacheBudgetMb = 128,
  }) : _bindings = VexumiFfiBindings.tryOpen() {
    if (_bindings != null) {
      _handle = _bindings.engineCreate(initialWidth, initialHeight, cacheBudgetMb);
      if (_handle != nullptr) {
        _textureId = _bindings.getTextureId(_handle);
      }
    }
  }

  final VexumiFfiBindings? _bindings;
  Pointer<VexEngineOpaque> _handle = nullptr;
  int _textureId = -1;
  Pointer<VexExportJobOpaque> _activeExport = nullptr;

  bool get isNativeReady => _bindings != null && _handle != nullptr;
  int get textureId => _textureId;

  void setPreviewResolution(int width, int height) {
    if (!isNativeReady) return;
    _bindings!.setPreviewSize(_handle, width, height);
  }

  void releaseProjectResources() {
    if (!isNativeReady) return;
    try {
      _bindings!.releaseProjectResources(_handle);
    } on ArgumentError {
      // Older DLL without release symbol.
    }
  }

  bool syncTimelineJson(String timelineJson) {
    if (!isNativeReady) return false;
    final ptr = timelineJson.toNativeUtf8();
    try {
      return _bindings!.syncTimelineJson(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  bool previewClipGeometry(String clipId, ClipCrop crop, ClipPlacement placement) {
    if (!isNativeReady) return false;
    final id = clipId.toNativeUtf8();
    final rect = placement.rect;
    final geometry = calloc<Double>(8);
    try {
      geometry
        ..[0] = crop.left
        ..[1] = crop.top
        ..[2] = crop.right
        ..[3] = crop.bottom
        ..[4] = rect.left
        ..[5] = rect.top
        ..[6] = rect.width
        ..[7] = rect.height;
      return _bindings!.previewClipGeometry(_handle, id, geometry);
    } on ArgumentError {
      return false;
    } finally {
      calloc.free(geometry);
      calloc.free(id);
    }
  }

  bool previewClipTransform(String clipId, ClipTransform transform) {
    if (!isNativeReady) return false;
    final id = clipId.toNativeUtf8();
    final values = calloc<Double>(6);
    try {
      values
        ..[0] = transform.posX
        ..[1] = transform.posY
        ..[2] = transform.scaleX
        ..[3] = transform.scaleY
        ..[4] = transform.rotationDeg
        ..[5] = transform.opacity;
      return _bindings!.previewClipTransform(_handle, id, values);
    } on ArgumentError {
      return false;
    } finally {
      calloc.free(values);
      calloc.free(id);
    }
  }

  void play() {
    if (!isNativeReady) return;
    _bindings!.play(_handle);
  }

  void setAudioGain(double gain, {bool monitor = false}) {
    if (!isNativeReady) return;
    _bindings!.setAudioGain(_handle, gain, monitor);
  }

  void pause() {
    if (!isNativeReady) return;
    _bindings!.pause(_handle);
  }

  void seekUs(int positionUs) {
    if (!isNativeReady) return;
    _bindings!.seekUs(_handle, positionUs < 0 ? 0 : positionUs);
  }

  void stepFrame(int deltaFrames) {
    if (!isNativeReady) return;
    _bindings!.stepFrame(_handle, deltaFrames);
  }

  EnginePlaybackSnapshot readPlaybackState() {
    if (!isNativeReady) return const EnginePlaybackSnapshot();
    final st = calloc<NativeVexPlaybackState>();
    try {
      _bindings!.getPlaybackState(_handle, st);
      final ref = st.ref;
      return EnginePlaybackSnapshot(
        positionUs: ref.positionUs,
        timelineDurationUs: ref.timelineDurationUs,
        isPlaying: ref.isPlaying != 0,
        previewWidth: ref.previewWidth,
        previewHeight: ref.previewHeight,
        gpuAccelerated: ref.gpuAccelerated != 0,
        hwDecodeActive: ref.hwDecodeActive != 0,
        isSeeking: ref.isSeeking != 0,
        lastCompositeUs: ref.lastCompositeUs,
        lastDecodeUs: ref.lastDecodeUs,
        framesRendered: ref.framesRendered,
        droppedFrames: ref.droppedFrames,
        seekRequests: ref.seekRequests,
        seekCompleted: ref.seekCompleted,
        staleFramesDropped: ref.staleFramesDropped,
        lastSeekLatencyUs: ref.lastSeekLatencyUs,
        textureRecreations: ref.textureRecreations,
      );
    } finally {
      calloc.free(st);
    }
  }

  /// Runs heavy FFmpeg media probing off the Flutter UI isolate.
  Future<ProbedMediaResult?> probeMediaAsync(String filePath) {
    return Isolate.run(() {
      final ffi = VexumiFfiBindings.tryOpen();
      if (ffi == null) return null;
      final pathPtr = filePath.toNativeUtf8();
      final info = calloc<NativeVexMediaInfo>();
      try {
        final ok = ffi.probeMedia(pathPtr, info);
        final r = info.ref;
        final type = switch (r.mediaType) {
          2 => MediaAssetType.image,
          3 => MediaAssetType.audio,
          _ => MediaAssetType.video,
        };
        return ProbedMediaResult(
          valid: ok && r.valid != 0,
          type: type,
          durationUs: r.durationUs,
          width: r.width,
          height: r.height,
          fpsNum: r.fpsNum > 0 ? r.fpsNum : 30,
          fpsDen: r.fpsDen > 0 ? r.fpsDen : 1,
          hasVideo: r.hasVideo != 0,
          hasAudio: r.hasAudio != 0,
          audioSampleRate: r.audioSampleRate,
          audioChannels: r.audioChannels,
          errorMessage: VexumiFfiBindings.readFixedUtf8(r.errorMessage, 256),
        );
      } finally {
        calloc.free(pathPtr);
        calloc.free(info);
      }
    });
  }

  Future<bool> extractThumbnailAsync(
    String filePath,
    int timestampUs,
    int maxWidth,
    int maxHeight,
    String outPngPath,
  ) {
    return Isolate.run(() {
      final ffi = VexumiFfiBindings.tryOpen();
      if (ffi == null) return false;
      final pIn = filePath.toNativeUtf8();
      final pOut = outPngPath.toNativeUtf8();
      try {
        return ffi.extractThumbnailPng(
          pIn,
          timestampUs,
          maxWidth,
          maxHeight,
          pOut,
        );
      } finally {
        calloc.free(pIn);
        calloc.free(pOut);
      }
    });
  }

  Future<List<double>> extractWaveformAsync(String filePath, int bucketCount) {
    return Isolate.run(() {
      final ffi = VexumiFfiBindings.tryOpen();
      if (ffi == null) return <double>[];
      final pIn = filePath.toNativeUtf8();
      final peaks = calloc<Float>(bucketCount);
      try {
        final ok = ffi.extractWaveformPeaks(pIn, bucketCount, peaks);
        if (!ok) return <double>[];
        return List<double>.generate(bucketCount, (i) => peaks[i]);
      } finally {
        calloc.free(pIn);
        calloc.free(peaks);
      }
    });
  }

  Future<bool> generateProxyAsync(
    String srcPath,
    String outProxyPath, {
    int maxHeight = 480,
  }) {
    return Isolate.run(() {
      final ffi = VexumiFfiBindings.tryOpen();
      if (ffi == null) return false;
      final pIn = srcPath.toNativeUtf8();
      final pOut = outProxyPath.toNativeUtf8();
      try {
        return ffi.generateProxyMp4(pIn, pOut, maxHeight);
      } finally {
        calloc.free(pIn);
        calloc.free(pOut);
      }
    });
  }

  /// Samples real video frames and returns normalized visual-change scores.
  /// Runs off the UI isolate.
  Future<List<double>> analyzeSceneChangesAsync(
    String filePath, {
    int sampleCount = 60,
  }) {
    final count = sampleCount.clamp(4, 120);
    return Isolate.run(() {
      final ffi = VexumiFfiBindings.tryOpen();
      if (ffi == null) return <double>[];
      final pathPtr = filePath.toNativeUtf8();
      final scores = calloc<Float>(count);
      try {
        final written =
            ffi.analyzeSceneChanges(pathPtr, count, scores, count);
        if (written <= 0) return <double>[];
        return List<double>.generate(written, (i) => scores[i]);
      } finally {
        calloc.free(pathPtr);
        calloc.free(scores);
      }
    });
  }

  bool startExport(String exportSpecJson) {
    if (!isNativeReady) return false;
    cleanupExportJob();
    final ptr = exportSpecJson.toNativeUtf8();
    try {
      _activeExport = _bindings!.exportStart(_handle, ptr);
      return _activeExport != nullptr;
    } finally {
      calloc.free(ptr);
    }
  }

  EngineExportProgress pollExport() {
    if (!isNativeReady || _activeExport == nullptr) {
      return const EngineExportProgress();
    }
    final st = calloc<NativeVexExportStatus>();
    try {
      _bindings!.exportPoll(_activeExport, st);
      final r = st.ref;
      return EngineExportProgress(
        state: r.state,
        progress: r.progress,
        currentFrame: r.currentFrame,
        totalFrames: r.totalFrames,
        elapsedMs: r.elapsedMs,
        selectedEncoder: VexumiFfiBindings.readFixedUtf8(r.selectedEncoder, 64),
        errorMessage: VexumiFfiBindings.readFixedUtf8(r.errorMessage, 256),
      );
    } finally {
      calloc.free(st);
    }
  }

  void cancelExport() {
    if (isNativeReady && _activeExport != nullptr) {
      _bindings!.exportCancel(_activeExport);
    }
  }

  void cleanupExportJob() {
    if (_bindings != null && _activeExport != nullptr) {
      _bindings.exportDestroy(_activeExport);
      _activeExport = nullptr;
    }
  }

  /// Renders the active timeline at [timestampUs] into a BGRA pixel buffer of
  /// `[width x height]` using the native engine compositor.
  Uint8List? renderFrameBgra(int timestampUs, int width, int height) {
    if (!isNativeReady || width <= 0 || height <= 0) return null;
    final byteCount = width * height * 4;
    final buf = calloc<Uint8>(byteCount);
    try {
      final ok = _bindings!.renderFrameBgra(
        _handle,
        timestampUs < 0 ? 0 : timestampUs,
        width,
        height,
        buf,
      );
      if (!ok) return null;
      return Uint8List.fromList(buf.asTypedList(byteCount));
    } finally {
      calloc.free(buf);
    }
  }

  void dispose() {
    cleanupExportJob();
    if (_bindings != null && _handle != nullptr) {
      _bindings.engineDestroy(_handle);
      _handle = nullptr;
    }
  }
}
