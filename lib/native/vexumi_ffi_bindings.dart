import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final class VexEngineOpaque extends Opaque {}
final class VexExportJobOpaque extends Opaque {}

final class NativeVexPublishMediaV1 extends Struct {
  @Int64()
  external int containerDurationUs;

  @Int64()
  external int videoDurationUs;

  @Int64()
  external int audioDurationUs;

  @Double()
  external double rotation;

  @Int32()
  external int hasRotation;

  @Int32()
  external int hasVideo;

  @Int32()
  external int hasAudio;

  @Int32()
  external int width;

  @Int32()
  external int height;

  @Int32()
  external int fpsNum;

  @Int32()
  external int fpsDen;

  @Int32()
  external int sarNum;

  @Int32()
  external int sarDen;

  @Int32()
  external int audioSampleRate;

  @Int32()
  external int audioChannels;

  @Array(32)
  external Array<Uint8> container;

  @Array(32)
  external Array<Uint8> videoCodec;

  @Array(32)
  external Array<Uint8> audioCodec;

  @Array(160)
  external Array<Uint8> error;
}

final class NativeVexMediaInfo extends Struct {
  @Int32()
  external int valid;

  @Int32()
  external int mediaType;

  @Int64()
  external int durationUs;

  @Int32()
  external int width;

  @Int32()
  external int height;

  @Int32()
  external int fpsNum;

  @Int32()
  external int fpsDen;

  @Int32()
  external int hasVideo;

  @Int32()
  external int hasAudio;

  @Int32()
  external int audioSampleRate;

  @Int32()
  external int audioChannels;

  @Int32()
  external int rotationDeg;

  @Array(64)
  external Array<Uint8> videoCodec;

  @Array(64)
  external Array<Uint8> audioCodec;

  @Array(256)
  external Array<Uint8> errorMessage;
}

final class NativeVexPlaybackState extends Struct {
  @Int64()
  external int positionUs;

  @Int64()
  external int timelineDurationUs;

  @Int32()
  external int isPlaying;

  @Int32()
  external int isSeeking;

  @Int32()
  external int previewWidth;

  @Int32()
  external int previewHeight;

  @Int32()
  external int gpuAccelerated;

  @Int32()
  external int hwDecodeActive;

  @Int64()
  external int lastDecodeUs;

  @Int64()
  external int lastCompositeUs;

  @Int64()
  external int framesRendered;

  @Int64()
  external int droppedFrames;

  @Double()
  external double audioClockDriftMs;

  @Int64()
  external int seekRequests;

  @Int64()
  external int seekCompleted;

  @Int64()
  external int staleFramesDropped;

  @Int64()
  external int lastSeekLatencyUs;

  @Int64()
  external int textureRecreations;
}

final class NativeVexExportStatus extends Struct {
  @Int32()
  external int state;

  @Double()
  external double progress;

  @Int64()
  external int currentFrame;

  @Int64()
  external int totalFrames;

  @Int64()
  external int elapsedMs;

  @Array(64)
  external Array<Uint8> selectedEncoder;

  @Array(256)
  external Array<Uint8> errorMessage;
}

typedef EngineCreateC = Pointer<VexEngineOpaque> Function(Int32, Int32, Int32);
typedef EngineCreateDart = Pointer<VexEngineOpaque> Function(int, int, int);

typedef EngineDestroyC = Void Function(Pointer<VexEngineOpaque>);
typedef EngineDestroyDart = void Function(Pointer<VexEngineOpaque>);

typedef GetTextureIdC = Int64 Function(Pointer<VexEngineOpaque>);
typedef GetTextureIdDart = int Function(Pointer<VexEngineOpaque>);

typedef SetPreviewSizeC = Void Function(Pointer<VexEngineOpaque>, Int32, Int32);
typedef SetPreviewSizeDart = void Function(Pointer<VexEngineOpaque>, int, int);

typedef SyncTimelineC = Bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>);
typedef SyncTimelineDart = bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>);

typedef EngineVoidC = Void Function(Pointer<VexEngineOpaque>);
typedef EngineVoidDart = void Function(Pointer<VexEngineOpaque>);

typedef SeekUsC = Void Function(Pointer<VexEngineOpaque>, Int64);
typedef SeekUsDart = void Function(Pointer<VexEngineOpaque>, int);

typedef StepFrameC = Void Function(Pointer<VexEngineOpaque>, Int32);
typedef StepFrameDart = void Function(Pointer<VexEngineOpaque>, int);

typedef GetPlaybackStateC = Void Function(
    Pointer<VexEngineOpaque>, Pointer<NativeVexPlaybackState>);
typedef GetPlaybackStateDart = void Function(
    Pointer<VexEngineOpaque>, Pointer<NativeVexPlaybackState>);

typedef ProbeMediaC = Bool Function(Pointer<Utf8>, Pointer<NativeVexMediaInfo>);
typedef ProbeMediaDart = bool Function(
    Pointer<Utf8>, Pointer<NativeVexMediaInfo>);

typedef ExtractThumbC = Bool Function(
    Pointer<Utf8>, Int64, Int32, Int32, Pointer<Utf8>);
typedef ExtractThumbDart = bool Function(
    Pointer<Utf8>, int, int, int, Pointer<Utf8>);

typedef ExtractWaveC = Bool Function(Pointer<Utf8>, Int32, Pointer<Float>);
typedef ExtractWaveDart = bool Function(Pointer<Utf8>, int, Pointer<Float>);

typedef GenerateProxyC = Bool Function(Pointer<Utf8>, Pointer<Utf8>, Int32);
typedef GenerateProxyDart = bool Function(Pointer<Utf8>, Pointer<Utf8>, int);

typedef AnalyzeScenesC = Int32 Function(Pointer<Utf8>, Int32, Pointer<Float>, Int32);
typedef AnalyzeScenesDart = int Function(Pointer<Utf8>, int, Pointer<Float>, int);

typedef ExportStartC = Pointer<VexExportJobOpaque> Function(
    Pointer<VexEngineOpaque>, Pointer<Utf8>);
typedef ExportStartDart = Pointer<VexExportJobOpaque> Function(
    Pointer<VexEngineOpaque>, Pointer<Utf8>);

typedef ExportPollC = Void Function(
    Pointer<VexExportJobOpaque>, Pointer<NativeVexExportStatus>);
typedef ExportPollDart = void Function(
    Pointer<VexExportJobOpaque>, Pointer<NativeVexExportStatus>);

typedef ExportVoidC = Void Function(Pointer<VexExportJobOpaque>);
typedef ExportVoidDart = void Function(Pointer<VexExportJobOpaque>);

typedef GetEncodersC = Int32 Function(Pointer<Utf8>, Int32);
typedef GetEncodersDart = int Function(Pointer<Utf8>, int);

typedef RenderFrameBgraC = Bool Function(
    Pointer<VexEngineOpaque>, Int64, Int32, Int32, Pointer<Uint8>);
typedef RenderFrameBgraDart = bool Function(
    Pointer<VexEngineOpaque>, int, int, int, Pointer<Uint8>);

class VexumiFfiBindings {
  VexumiFfiBindings._(this.lib)
      : engineCreate =
            lib.lookupFunction<EngineCreateC, EngineCreateDart>('vex_engine_create'),
        engineDestroy = lib
            .lookupFunction<EngineDestroyC, EngineDestroyDart>('vex_engine_destroy'),
        getTextureId = lib
            .lookupFunction<GetTextureIdC, GetTextureIdDart>('vex_engine_get_texture_id'),
        setPreviewSize = lib.lookupFunction<SetPreviewSizeC, SetPreviewSizeDart>(
            'vex_engine_set_preview_size'),
        syncTimelineJson = lib.lookupFunction<SyncTimelineC, SyncTimelineDart>(
            'vex_engine_sync_timeline_json'),
        setAudioGain = lib.lookupFunction<
            Void Function(Pointer<VexEngineOpaque>, Float, Bool),
            void Function(Pointer<VexEngineOpaque>, double, bool)>(
            'vex_engine_set_audio_gain'),
        play = lib.lookupFunction<EngineVoidC, EngineVoidDart>('vex_engine_play'),
        pause = lib.lookupFunction<EngineVoidC, EngineVoidDart>('vex_engine_pause'),
        seekUs = lib.lookupFunction<SeekUsC, SeekUsDart>('vex_engine_seek_us'),
        stepFrame =
            lib.lookupFunction<StepFrameC, StepFrameDart>('vex_engine_step_frame'),
        getPlaybackState =
            lib.lookupFunction<GetPlaybackStateC, GetPlaybackStateDart>(
                'vex_engine_get_playback_state'),
        probeMedia =
            lib.lookupFunction<ProbeMediaC, ProbeMediaDart>('vex_probe_media'),
        extractThumbnailPng =
            lib.lookupFunction<ExtractThumbC, ExtractThumbDart>(
                'vex_extract_thumbnail_png'),
        extractWaveformPeaks =
            lib.lookupFunction<ExtractWaveC, ExtractWaveDart>(
                'vex_extract_waveform_peaks'),
        generateProxyMp4 =
            lib.lookupFunction<GenerateProxyC, GenerateProxyDart>(
                'vex_generate_proxy_mp4'),
        analyzeSceneChanges =
            lib.lookupFunction<AnalyzeScenesC, AnalyzeScenesDart>(
                'vex_analyze_scene_changes'),
        exportStart =
            lib.lookupFunction<ExportStartC, ExportStartDart>('vex_export_start'),
        exportPoll =
            lib.lookupFunction<ExportPollC, ExportPollDart>('vex_export_poll'),
        exportCancel =
            lib.lookupFunction<ExportVoidC, ExportVoidDart>('vex_export_cancel'),
        exportDestroy =
            lib.lookupFunction<ExportVoidC, ExportVoidDart>('vex_export_destroy'),
        getAvailableH264Encoders =
            lib.lookupFunction<GetEncodersC, GetEncodersDart>(
                'vex_get_available_h264_encoders'),
        renderFrameBgra =
            lib.lookupFunction<RenderFrameBgraC, RenderFrameBgraDart>(
                'vex_engine_render_frame_bgra');

  T inspectPublishMedia<T>(
    String filePath,
    T Function(NativeVexPublishMediaV1) read,
  ) {
    final probe = lib
        .lookupFunction<
          Bool Function(Pointer<Utf8>, Pointer<NativeVexPublishMediaV1>),
          bool Function(Pointer<Utf8>, Pointer<NativeVexPublishMediaV1>)
        >('vex_probe_publish_media_v1');
    final path = filePath.toNativeUtf8();
    final info = calloc<NativeVexPublishMediaV1>();
    try {
      if (!probe(path, info)) {
        throw FormatException(readFixedUtf8(info.ref.error, 160));
      }
      return read(info.ref);
    } finally {
      calloc.free(path);
      calloc.free(info);
    }
  }

  final DynamicLibrary lib;
  final EngineCreateDart engineCreate;
  final EngineDestroyDart engineDestroy;
  final GetTextureIdDart getTextureId;
  final SetPreviewSizeDart setPreviewSize;
  final SyncTimelineDart syncTimelineJson;
  late final previewClipGeometry = lib.lookupFunction<
      Bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>, Pointer<Double>),
      bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>, Pointer<Double>)>(
    'vex_engine_preview_clip_geometry',
  );
  late final previewClipTransform = lib.lookupFunction<
      Bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>, Pointer<Double>),
      bool Function(Pointer<VexEngineOpaque>, Pointer<Utf8>, Pointer<Double>)>(
    'vex_engine_preview_clip_transform',
  );
  late final releaseProjectResources = lib.lookupFunction<
      EngineVoidC, EngineVoidDart>(
    'vex_engine_release_project_resources',
  );
  final void Function(Pointer<VexEngineOpaque>, double, bool) setAudioGain;
  final EngineVoidDart play;
  final EngineVoidDart pause;
  final SeekUsDart seekUs;
  final StepFrameDart stepFrame;
  final GetPlaybackStateDart getPlaybackState;
  final ProbeMediaDart probeMedia;
  final ExtractThumbDart extractThumbnailPng;
  final ExtractWaveDart extractWaveformPeaks;
  final GenerateProxyDart generateProxyMp4;
  final AnalyzeScenesDart analyzeSceneChanges;
  final ExportStartDart exportStart;
  final ExportPollDart exportPoll;
  final ExportVoidDart exportCancel;
  final ExportVoidDart exportDestroy;
  final GetEncodersDart getAvailableH264Encoders;
  final RenderFrameBgraDart renderFrameBgra;

  static VexumiFfiBindings? tryOpen() {
    final candidates = <String>[];
    if (Platform.isWindows) {
      candidates.add('vexumi_engine.dll');
      final exeDir = p.dirname(Platform.resolvedExecutable);
      candidates.add(p.join(exeDir, 'vexumi_engine.dll'));
      candidates.add(p.join(
        Directory.current.path,
        'native',
        'vexumi_engine',
        'build',
        'Release',
        'vexumi_engine.dll',
      ));
    } else if (Platform.isMacOS) {
      candidates.add('libvexumi_engine.dylib');
    } else if (Platform.isLinux || Platform.isAndroid) {
      candidates.add('libvexumi_engine.so');
    }

    for (final path in candidates) {
      try {
        if (Platform.isWindows &&
            (path.contains('\\') || path.contains('/'))) {
          final file = File(path);
          if (!file.existsSync()) continue;
          final absPath = file.absolute.path;
          _preloadWindowsLibraryWithAlteredSearchPath(absPath);
          final dl = DynamicLibrary.open(absPath);
          return VexumiFfiBindings._(dl);
        }
        final dl = DynamicLibrary.open(path);
        return VexumiFfiBindings._(dl);
      } catch (_) {
        // Try next candidate
      }
    }
    return null;
  }

  static void _preloadWindowsLibraryWithAlteredSearchPath(String absPath) {
    final k32 = DynamicLibrary.open('kernel32.dll');
    final loadEx = k32.lookupFunction<
        Pointer<Void> Function(Pointer<Utf16>, Pointer<Void>, Uint32),
        Pointer<Void> Function(
            Pointer<Utf16>, Pointer<Void>, int)>('LoadLibraryExW');
    final ptr = absPath.toNativeUtf16();
    try {
      // LOAD_WITH_ALTERED_SEARCH_PATH (0x00000008) lets vexumi_engine.dll resolve
      // sibling FFmpeg LGPL DLLs from its own directory during headless tests.
      loadEx(ptr, nullptr, 0x00000008);
    } finally {
      calloc.free(ptr);
    }
  }

  static String readFixedUtf8(Array<Uint8> arr, int maxLen) {
    final bytes = <int>[];
    for (var i = 0; i < maxLen; i++) {
      final b = arr[i];
      if (b == 0) break;
      bytes.add(b);
    }
    return String.fromCharCodes(bytes);
  }
}
