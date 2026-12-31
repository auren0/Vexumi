import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

// Standalone Dart CLI benchmark for Vexumi native export (tool/qa/).
// Never touches user data; operates strictly on paths passed via CLI args.

final class _VexExportStatus extends Struct {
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

final class _ProcessMemoryCountersEx extends Struct {
  @Uint32()
  external int cb;
  @Uint32()
  external int pageFaultCount;
  @IntPtr()
  external int peakWorkingSetSize;
  @IntPtr()
  external int workingSetSize;
  @IntPtr()
  external int quotaPeakPagedPoolUsage;
  @IntPtr()
  external int quotaPagedPoolUsage;
  @IntPtr()
  external int quotaPeakNonPagedPoolUsage;
  @IntPtr()
  external int quotaNonPagedPoolUsage;
  @IntPtr()
  external int pagefileUsage;
  @IntPtr()
  external int peakPagefileUsage;
  @IntPtr()
  external int privateUsage;
}

typedef _ExportStartC = Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>);
typedef _ExportStartD = Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>);
typedef _ExportPollC = Void Function(Pointer<Void>, Pointer<_VexExportStatus>);
typedef _ExportPollD = void Function(Pointer<Void>, Pointer<_VexExportStatus>);
typedef _ExportDestroyC = Void Function(Pointer<Void>);
typedef _ExportDestroyD = void Function(Pointer<Void>);
typedef _GetEncodersC = Int32 Function(Pointer<Utf8>, Int32);
typedef _GetEncodersD = int Function(Pointer<Utf8>, int);

typedef _GetCurrentProcessC = IntPtr Function();
typedef _GetCurrentProcessD = int Function();
typedef _GetProcessMemoryInfoC = Int32 Function(
    IntPtr, Pointer<_ProcessMemoryCountersEx>, Uint32);
typedef _GetProcessMemoryInfoD = int Function(
    int, Pointer<_ProcessMemoryCountersEx>, int);

final class _FileTime extends Struct {
  @Uint32()
  external int low;
  @Uint32()
  external int high;
}

typedef _GetProcessTimesC = Int32 Function(
    IntPtr, Pointer<_FileTime>, Pointer<_FileTime>, Pointer<_FileTime>, Pointer<_FileTime>);
typedef _GetProcessTimesD = int Function(
    int, Pointer<_FileTime>, Pointer<_FileTime>, Pointer<_FileTime>, Pointer<_FileTime>);

int _readProcessCpuUs() {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final getProc = k32.lookupFunction<_GetCurrentProcessC, _GetCurrentProcessD>(
      'GetCurrentProcess');
  final getTimes = k32.lookupFunction<_GetProcessTimesC, _GetProcessTimesD>(
      'GetProcessTimes');
  final c = calloc<_FileTime>();
  final e = calloc<_FileTime>();
  final k = calloc<_FileTime>();
  final u = calloc<_FileTime>();
  try {
    if (getTimes(getProc(), c, e, k, u) == 0) return 0;
    final k100ns = (k.ref.high << 32) | k.ref.low;
    final u100ns = (u.ref.high << 32) | u.ref.low;
    return (k100ns + u100ns) ~/ 10;
  } finally {
    calloc.free(c);
    calloc.free(e);
    calloc.free(k);
    calloc.free(u);
  }
}

class _MemStats {
  const _MemStats(this.wsMb, this.peakWsMb, this.privateMb);
  final double wsMb;
  final double peakWsMb;
  final double privateMb;
}

_MemStats _readMemory() {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final getProc = k32.lookupFunction<_GetCurrentProcessC, _GetCurrentProcessD>(
      'GetCurrentProcess');
  final getMem =
      k32.lookupFunction<_GetProcessMemoryInfoC, _GetProcessMemoryInfoD>(
          'K32GetProcessMemoryInfo');
  final buf = calloc<_ProcessMemoryCountersEx>();
  try {
    buf.ref.cb = sizeOf<_ProcessMemoryCountersEx>();
    final ok = getMem(getProc(), buf, buf.ref.cb);
    if (ok == 0) return const _MemStats(0, 0, 0);
    const mb = 1024.0 * 1024.0;
    return _MemStats(
      buf.ref.workingSetSize / mb,
      buf.ref.peakWorkingSetSize / mb,
      buf.ref.privateUsage / mb,
    );
  } finally {
    calloc.free(buf);
  }
}

String _readFixedUtf8(Array<Uint8> arr, int maxLen) {
  final bytes = <int>[];
  for (var i = 0; i < maxLen; i++) {
    final b = arr[i];
    if (b == 0) break;
    bytes.add(b);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

Map<String, dynamic> _buildScenarioSpec({
  required String name,
  required String src1080,
  required String src4k,
  required String outPath,
  required String encoder,
}) {
  final tracks = [
    {'id': 'v1', 'kind': 'video', 'order': 0, 'muted': false, 'hidden': false, 'volume': 1.0},
    {'id': 'v2', 'kind': 'video', 'order': 1, 'muted': false, 'hidden': false, 'volume': 1.0},
    {'id': 't1', 'kind': 'text', 'order': 2, 'muted': false, 'hidden': false, 'volume': 1.0},
  ];

  Map<String, dynamic> textClip(String id, int startUs, int durUs, String content) => {
        'id': id,
        'trackId': 't1',
        'kind': 'text',
        'timelineStartUs': startUs,
        'durationUs': durUs,
        'transform': {
          'posX': 0.0,
          'posY': -0.35,
          'scaleX': 1.0,
          'scaleY': 1.0,
          'rotationDeg': 0.0,
          'opacity': 1.0,
          'keyframes': {
            'posY': {
              'enabled': true,
              'keyframes': [
                {'id': 'k1', 'offsetUs': 0, 'value': -0.45, 'interpolation': 'ease_out'},
                {'id': 'k2', 'offsetUs': durUs, 'value': -0.25, 'interpolation': 'linear'},
              ],
            },
          },
        },
        'text': {
          'content': content,
          'fontFamily': 'Segoe UI',
          'fontSize': 60.0,
          'colorArgb': 0xFFFFFFFF,
          'align': 'center',
          'shadowEnabled': true,
          'shadowColorArgb': 0xCC000000,
          'shadowOffsetX': 2.0,
          'shadowOffsetY': 3.0,
          'strokeEnabled': true,
          'strokeColorArgb': 0xFF101828,
          'strokeWidth': 2.5,
          'animation': 'fadeIn',
        },
      };

  Map<String, dynamic> fxVideoClip({
    required String id,
    required String trackId,
    required String src,
    required int startUs,
    required int durUs,
    int sourceInUs = 0,
    bool videoOnly = false,
    bool pip = false,
    bool withBlur = false,
  }) {
    final map = <String, dynamic>{
      'id': id,
      'trackId': trackId,
      'kind': 'video',
      'sourcePath': src,
      'audioSourcePath': videoOnly ? '' : src,
      'timelineStartUs': startUs,
      'durationUs': durUs,
      'sourceInUs': sourceInUs,
      'speed': 1.0,
      'volume': videoOnly ? 0.0 : 1.0,
      'videoOnly': videoOnly,
      'transform': {
        'posX': pip ? 0.45 : 0.0,
        'posY': pip ? 0.38 : 0.0,
        'scaleX': pip ? 0.34 : 1.02,
        'scaleY': pip ? 0.34 : 1.02,
        'rotationDeg': 0.0,
        'opacity': 1.0,
        'keyframes': {
          'posX': {
            'enabled': true,
            'keyframes': [
              {'id': '${id}_x0', 'offsetUs': 0, 'value': pip ? 0.38 : -0.02, 'interpolation': 'ease_in_out'},
              {'id': '${id}_x1', 'offsetUs': durUs, 'value': pip ? 0.50 : 0.02, 'interpolation': 'linear'},
            ],
          },
          'scaleX': {
            'enabled': true,
            'keyframes': [
              {'id': '${id}_s0', 'offsetUs': 0, 'value': pip ? 0.32 : 1.0, 'interpolation': 'bezier'},
              {'id': '${id}_s1', 'offsetUs': durUs, 'value': pip ? 0.38 : 1.08, 'interpolation': 'linear'},
            ],
          },
          'scaleY': {
            'enabled': true,
            'keyframes': [
              {'id': '${id}_sy0', 'offsetUs': 0, 'value': pip ? 0.32 : 1.0, 'interpolation': 'bezier'},
              {'id': '${id}_sy1', 'offsetUs': durUs, 'value': pip ? 0.38 : 1.08, 'interpolation': 'linear'},
            ],
          },
          'rotationDeg': {
            'enabled': true,
            'keyframes': [
              {'id': '${id}_r0', 'offsetUs': 0, 'value': pip ? -2.0 : -1.0, 'interpolation': 'linear'},
              {'id': '${id}_r1', 'offsetUs': durUs, 'value': pip ? 2.0 : 1.0, 'interpolation': 'linear'},
            ],
          },
        },
      },
      'effects': {
        'brightness': 0.04,
        'contrast': 1.08,
        'saturation': 1.12,
        'blurRadius': withBlur ? 3.0 : 0.0,
        'grayscale': 0.0,
      },
      'transitionIn': {'kind': 'cross_dissolve', 'durationUs': 400000},
      'transitionOut': {'kind': 'fade_black', 'durationUs': 300000},
    };
    if (pip) {
      map['crop'] = {'left': 0.05, 'top': 0.05, 'right': 0.05, 'bottom': 0.05};
    }
    return map;
  }

  int width = 1920;
  int height = 1080;
  int bitrate = 8000;
  final clips = <Map<String, dynamic>>[];

  switch (name) {
    case '1080p60_short_clean':
      clips.add({
        'id': 'c1',
        'trackId': 'v1',
        'kind': 'video',
        'sourcePath': src1080,
        'audioSourcePath': src1080,
        'timelineStartUs': 0,
        'durationUs': 5000000,
        'sourceInUs': 0,
      });
      break;

    case '1080p60_short_fx':
      clips.add(fxVideoClip(
        id: 'c1',
        trackId: 'v1',
        src: src1080,
        startUs: 0,
        durUs: 5000000,
      ));
      clips.add(fxVideoClip(
        id: 'c_pip',
        trackId: 'v2',
        src: src1080,
        startUs: 500000,
        durUs: 4000000,
        sourceInUs: 2000000,
        videoOnly: true,
        pip: true,
      ));
      clips.add(textClip('t_title', 0, 5000000, 'Vexumi 9.6.9 Export Bench'));
      break;

    case '1080p60_long_fx':
      for (var i = 0; i < 4; i++) {
        clips.add(fxVideoClip(
          id: 'c_$i',
          trackId: 'v1',
          src: src1080,
          startUs: i * 5000000,
          durUs: 5000000,
          sourceInUs: (i % 2) * 2000000,
        ));
      }
      clips.add(fxVideoClip(
        id: 'c_pip_long',
        trackId: 'v2',
        src: src1080,
        startUs: 2000000,
        durUs: 8000000,
        sourceInUs: 1000000,
        videoOnly: true,
        pip: true,
      ));
      clips.add(textClip('t_long_1', 0, 10000000, 'Long Export Part 1'));
      clips.add(textClip('t_long_2', 10000000, 10000000, 'Long Export Part 2'));
      break;

    case '1080p60_200clips':
      // 200 clips x 0.05s = 10s = 600 frames, cycling through source offsets
      const sliceUs = 50000;
      for (var i = 0; i < 200; i++) {
        final srcIn = (i * sliceUs) % 8000000;
        clips.add({
          'id': 'c200_$i',
          'trackId': 'v1',
          'kind': 'video',
          'sourcePath': src1080,
          'audioSourcePath': src1080,
          'timelineStartUs': i * sliceUs,
          'durationUs': sliceUs,
          'sourceInUs': srcIn,
          'effects': {
            'brightness': (i % 3 == 0) ? 0.03 : 0.0,
            'contrast': (i % 3 == 0) ? 1.05 : 1.0,
            'saturation': 1.0,
            'blurRadius': 0.0,
            'grayscale': 0.0,
          },
        });
      }
      clips.add(textClip('t_200', 0, 10000000, '200 Clips Benchmark'));
      break;

    case '4k60_short_clean':
      width = 3840;
      height = 2160;
      bitrate = 25000;
      clips.add({
        'id': 'c4k_1',
        'trackId': 'v1',
        'kind': 'video',
        'sourcePath': src4k,
        'audioSourcePath': src4k,
        'timelineStartUs': 0,
        'durationUs': 3000000,
        'sourceInUs': 0,
      });
      break;

    case '4k60_short_fx':
      width = 3840;
      height = 2160;
      bitrate = 25000;
      clips.add(fxVideoClip(
        id: 'c4k_fx',
        trackId: 'v1',
        src: src4k,
        startUs: 0,
        durUs: 3000000,
      ));
      clips.add(fxVideoClip(
        id: 'c4k_pip',
        trackId: 'v2',
        src: src1080,
        startUs: 300000,
        durUs: 2400000,
        sourceInUs: 1000000,
        videoOnly: true,
        pip: true,
      ));
      clips.add(textClip('t_4k', 0, 3000000, '4K60 Effects & Keyframes'));
      break;

    case '4k60_long_fx':
      width = 3840;
      height = 2160;
      bitrate = 25000;
      for (var i = 0; i < 2; i++) {
        clips.add(fxVideoClip(
          id: 'c4k_l_$i',
          trackId: 'v1',
          src: src4k,
          startUs: i * 5000000,
          durUs: 5000000,
          sourceInUs: (i % 2) * 2000000,
        ));
      }
      clips.add(textClip('t_4k_l', 0, 10000000, '4K60 10s Export'));
      break;

    default:
      throw ArgumentError('Unknown scenario: $name');
  }

  return {
    'outputPath': outPath,
    'width': width,
    'height': height,
    'fpsNum': 60,
    'fpsDen': 1,
    'videoBitrateKbps': bitrate,
    'audioBitrateKbps': 192,
    'preferredEncoder': encoder,
    'timeline': {
      'width': width,
      'height': height,
      'fpsNum': 60,
      'fpsDen': 1,
      'masterGain': 1.0,
      'backgroundArgb': 0xFF000000,
      'tracks': tracks,
      'clips': clips,
    },
  };
}

void main(List<String> args) {
  String dllPath = 'native/vexumi_engine/build/Release/vexumi_engine.dll';
  String src1080 = '';
  String src4k = '';
  String outDir = '';
  String scenario = '1080p60_short_clean';
  String encoder = 'auto';
  String outJson = '';

  for (final a in args) {
    if (a.startsWith('--dll=')) dllPath = a.substring(6);
    if (a.startsWith('--src1080=')) src1080 = a.substring(10);
    if (a.startsWith('--src4k=')) src4k = a.substring(8);
    if (a.startsWith('--out-dir=')) outDir = a.substring(10);
    if (a.startsWith('--scenario=')) scenario = a.substring(11);
    if (a.startsWith('--encoder=')) encoder = a.substring(10);
    if (a.startsWith('--out-json=')) outJson = a.substring(11);
  }

  if (outDir.isEmpty) {
    stderr.writeln('Missing --out-dir');
    exit(2);
  }

  final lib = DynamicLibrary.open(dllPath);
  final exportStart =
      lib.lookupFunction<_ExportStartC, _ExportStartD>('vex_export_start');
  final exportPoll =
      lib.lookupFunction<_ExportPollC, _ExportPollD>('vex_export_poll');
  final exportDestroy =
      lib.lookupFunction<_ExportDestroyC, _ExportDestroyD>('vex_export_destroy');
  final getEncoders = lib.lookupFunction<_GetEncodersC, _GetEncodersD>(
      'vex_get_available_h264_encoders');

  final encBuf = calloc<Uint8>(256);
  String availableEncoders = '';
  try {
    getEncoders(encBuf.cast<Utf8>(), 256);
    availableEncoders = encBuf.cast<Utf8>().toDartString();
  } finally {
    calloc.free(encBuf);
  }

  final outMp4 = '$outDir${Platform.pathSeparator}${scenario}_$encoder.mp4';
  final spec = _buildScenarioSpec(
    name: scenario,
    src1080: src1080,
    src4k: src4k,
    outPath: outMp4,
    encoder: encoder,
  );
  final specStr = jsonEncode(spec);
  final memBefore = _readMemory();

  final specPtr = specStr.toNativeUtf8();
  final cpuStartUs = _readProcessCpuUs();
  final sw = Stopwatch()..start();
  final job = exportStart(nullptr, specPtr);
  calloc.free(specPtr);

  if (job == nullptr) {
    stderr.writeln('vex_export_start returned nullptr');
    exit(1);
  }

  final st = calloc<_VexExportStatus>();
  double peakWsMb = memBefore.wsMb;
  double peakPrivMb = memBefore.privateMb;
  var finalState = 0;
  var currentFrame = 0;
  var totalFrames = 0;
  var elapsedMs = 0;
  var selectedEncoder = '';
  var errorMsg = '';

  try {
    while (true) {
      exportPoll(job, st);
      finalState = st.ref.state;
      currentFrame = st.ref.currentFrame;
      totalFrames = st.ref.totalFrames;
      elapsedMs = st.ref.elapsedMs;
      selectedEncoder = _readFixedUtf8(st.ref.selectedEncoder, 64);
      errorMsg = _readFixedUtf8(st.ref.errorMessage, 256);
      final m = _readMemory();
      if (m.wsMb > peakWsMb) peakWsMb = m.wsMb;
      if (m.privateMb > peakPrivMb) peakPrivMb = m.privateMb;
      if (finalState >= 2) break;
      sleep(const Duration(milliseconds: 50));
    }
  } finally {
    sw.stop();
    calloc.free(st);
    exportDestroy(job);
  }

  final cpuDeltaUs = _readProcessCpuUs() - cpuStartUs;
  final logicalCpus = Platform.numberOfProcessors;
  final wallUs = sw.elapsedMicroseconds;
  final procCpuAvgPct = (wallUs > 0 && logicalCpus > 0)
      ? (cpuDeltaUs / (wallUs * logicalCpus)) * 100.0
      : 0.0;
  final procCpuSingleCorePct =
      wallUs > 0 ? (cpuDeltaUs / wallUs) * 100.0 : 0.0;

  final memAfter = _readMemory();
  final wallSec = sw.elapsedMilliseconds / 1000.0;
  final fps = wallSec > 0 ? (totalFrames / wallSec) : 0.0;
  final realtimeX = fps / 60.0;
  final fileBytes = File(outMp4).existsSync() ? File(outMp4).lengthSync() : 0;

  final result = {
    'scenario': scenario,
    'requestedEncoder': encoder,
    'selectedEncoder': selectedEncoder,
    'availableEncodersReported': availableEncoders,
    'state': finalState,
    'error': errorMsg,
    'width': spec['width'],
    'height': spec['height'],
    'videoBitrateKbps': spec['videoBitrateKbps'],
    'currentFrame': currentFrame,
    'totalFrames': totalFrames,
    'engineElapsedMs': elapsedMs,
    'wallMs': sw.elapsedMilliseconds,
    'exportFps': double.parse(fps.toStringAsFixed(2)),
    'realtimeRatio': double.parse(realtimeX.toStringAsFixed(3)),
    'outputPath': outMp4,
    'outputBytes': fileBytes,
    'memBeforeWsMb': double.parse(memBefore.wsMb.toStringAsFixed(1)),
    'memBeforePrivMb': double.parse(memBefore.privateMb.toStringAsFixed(1)),
    'memPeakWsMb': double.parse(peakWsMb.toStringAsFixed(1)),
    'memPeakPrivMb': double.parse(peakPrivMb.toStringAsFixed(1)),
    'memAfterWsMb': double.parse(memAfter.wsMb.toStringAsFixed(1)),
    'memAfterPrivMb': double.parse(memAfter.privateMb.toStringAsFixed(1)),
    'procCpuAvgAllCoresPct': double.parse(procCpuAvgPct.toStringAsFixed(1)),
    'procCpuAvgSingleCorePct': double.parse(procCpuSingleCorePct.toStringAsFixed(1)),
  };

  final encoded = const JsonEncoder.withIndent('  ').convert(result);
  if (outJson.isNotEmpty) {
    File(outJson).writeAsStringSync(encoded);
  }
  stdout.writeln(encoded);
  if (finalState != 2) exit(1);
}
