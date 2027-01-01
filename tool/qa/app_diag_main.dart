// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_scheduler.dart';
import 'package:vexumi/main.dart' show VexumiApp;
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/export_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';

// Standalone Profile-mode diagnostics harness for startup & RAM (tool/qa/).
// Never included in lib/ or Release builds; always runs in an isolated temp dir.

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

typedef _GetCurrentProcessC = IntPtr Function();
typedef _GetCurrentProcessD = int Function();
typedef _GetProcessMemoryInfoC = Int32 Function(
    IntPtr, Pointer<_ProcessMemoryCountersEx>, Uint32);
typedef _GetProcessMemoryInfoD = int Function(
    int, Pointer<_ProcessMemoryCountersEx>, int);

final _k32 = DynamicLibrary.open('kernel32.dll');
final _getCurrentProcess =
    _k32.lookupFunction<_GetCurrentProcessC, _GetCurrentProcessD>(
        'GetCurrentProcess');
final _getProcessMemoryInfo =
    _k32.lookupFunction<_GetProcessMemoryInfoC, _GetProcessMemoryInfoD>(
        'K32GetProcessMemoryInfo');

Map<String, Object?> _sampleMem() {
  final buf = calloc<_ProcessMemoryCountersEx>();
  try {
    buf.ref.cb = sizeOf<_ProcessMemoryCountersEx>();
    final ok = _getProcessMemoryInfo(_getCurrentProcess(), buf, buf.ref.cb);
    const mb = 1024.0 * 1024.0;
    final imgCache = PaintingBinding.instance.imageCache;
    return {
      'wsMb': ok == 0 ? 0.0 : _r(buf.ref.workingSetSize / mb),
      'peakWsMb': ok == 0 ? 0.0 : _r(buf.ref.peakWorkingSetSize / mb),
      'privMb': ok == 0 ? 0.0 : _r(buf.ref.privateUsage / mb),
      'dartRssMb': _r(ProcessInfo.currentRss / mb),
      'imageCacheMb': _r(imgCache.currentSizeBytes / mb),
      'imageCacheCount': imgCache.currentSize,
    };
  } finally {
    calloc.free(buf);
  }
}

double _r(double v) => double.parse(v.toStringAsFixed(2));

Map<String, String> _parseArgs(List<String> args) {
  final map = <String, String>{};
  for (final a in args) {
    if (a.startsWith('--')) {
      final eq = a.indexOf('=');
      if (eq > 2) {
        map[a.substring(2, eq)] = a.substring(eq + 1);
      } else {
        map[a.substring(2)] = 'true';
      }
    }
  }
  return map;
}

void _seedSyntheticProjects(String dataRoot, int count) {
  if (count <= 0) return;
  final projDir = Directory(p.join(dataRoot, 'vexumi_data', 'projects'));
  projDir.createSync(recursive: true);
  final now = DateTime.now().toIso8601String();
  for (var i = 0; i < count; i++) {
    final clips = <Map<String, dynamic>>[];
    for (var c = 0; c < 40; c++) {
      clips.add({
        'id': 'c_${i}_$c',
        'trackId': 'v1',
        'kind': 'video',
        'name': 'Clip $c',
        'assetId': 'a_0',
        'timelineStartUs': c * 1000000,
        'durationUs': 1000000,
        'sourceInUs': 0,
        'maxSourceDurationUs': 10000000,
        'speed': 1.0,
        'volume': 1.0,
        'fadeInUs': 0,
        'fadeOutUs': 0,
        'transform': const ClipTransform().toJson(),
        'crop': const ClipCrop().toJson(),
        'effects': const ClipEffects().toJson(),
        'transitionIn': const ClipTransition().toJson(),
        'transitionOut': const ClipTransition().toJson(),
      });
    }
    final projJson = {
      'id': 'seed_proj_$i',
      'name': 'Seed Project $i',
      'schemaVersion': 1,
      'width': 1920,
      'height': 1080,
      'fps': {'num': 60, 'den': 1},
      'updatedAtIso': now,
      'createdAtIso': now,
      'assets': [
        {
          'id': 'a_0',
          'name': 'sample.mp4',
          'filePath': p.join(dataRoot, 'nonexistent_$i.mp4'),
          'type': 'video',
          'durationUs': 10000000,
          'width': 1920,
          'height': 1080,
          'hasAudio': true,
          'waveformPeaks': List<double>.generate(160, (k) => (k % 10) / 10.0),
        },
      ],
      'tracks': [
        {'id': 'v1', 'name': 'Video 1', 'kind': 'video', 'order': 0},
      ],
      'clips': clips,
      'markers': <Object>[],
    };
    File(p.join(projDir.path, 'seed_proj_$i.vxproj'))
        .writeAsStringSync(jsonEncode(projJson));
  }
}

Future<void> main(List<String> args) async {
  final tMainEntryUs = DateTime.now().microsecondsSinceEpoch;
  final parsed = _parseArgs(args);
  final mode = parsed['mode'] ?? 'startup';
  final outJson = parsed['out'] ?? '';
  final launchUs = int.tryParse(parsed['launch-us'] ?? '') ?? tMainEntryUs;
  final seedProjects = int.tryParse(parsed['seed-projects'] ?? '') ?? 0;
  final profileDirArg = parsed['profile-dir'] ?? '';
  final src1080 = parsed['src1080'] ?? '';
  final src4k = parsed['src4k'] ?? '';
  final ramCycles = int.tryParse(parsed['cycles'] ?? '') ?? 5;

  WidgetsFlutterBinding.ensureInitialized();
  final tBindingDoneUs = DateTime.now().microsecondsSinceEpoch;

  final ownTemp = profileDirArg.isEmpty;
  final profileDir = ownTemp
      ? Directory.systemTemp.createTempSync('vexumi_qa_diag_')
      : (Directory(profileDirArg)..createSync(recursive: true));

  try {
    Map<String, Object?> result;
    if (mode == 'startup') {
      result = await _runStartupFull(
        profileDir: profileDir.path,
        launchUs: launchUs,
        tMainEntryUs: tMainEntryUs,
        tBindingDoneUs: tBindingDoneUs,
        seedProjects: seedProjects,
      );
    } else if (mode == 'startup_phases') {
      result = await _runStartupPhases(
        profileDir: profileDir.path,
        launchUs: launchUs,
        tMainEntryUs: tMainEntryUs,
        tBindingDoneUs: tBindingDoneUs,
        seedProjects: seedProjects,
      );
    } else if (mode == 'ram') {
      result = await _runRamSuite(
        profileDir: profileDir.path,
        src1080: src1080,
        src4k: src4k,
        cycleCount: ramCycles,
      );
    } else {
      throw ArgumentError('Unknown mode: $mode');
    }

    final encoded = const JsonEncoder.withIndent('  ').convert(result);
    if (outJson.isNotEmpty) {
      File(outJson).writeAsStringSync(encoded);
    }
    stdout.writeln('VEXUMI_DIAG_JSON_BEGIN');
    stdout.writeln(encoded);
    stdout.writeln('VEXUMI_DIAG_JSON_END');
  } catch (e, st) {
    stderr.writeln('Diag failed: $e\n$st');
    exitCode = 1;
  } finally {
    if (ownTemp) {
      try {
        profileDir.deleteSync(recursive: true);
      } catch (_) {}
    }
    exit(exitCode);
  }
}

final class _StartupProviderObserver extends ProviderObserver {
  final Set<String> added = <String>{};

  @override
  void didAddProvider(ProviderObserverContext context, Object? value) {
    final name = context.provider.name ?? context.provider.runtimeType.toString();
    final valType = value?.runtimeType.toString() ?? 'null';
    added.add('$name:$valType');
  }
}

Future<Map<String, Object?>> _runStartupFull({
  required String profileDir,
  required int launchUs,
  required int tMainEntryUs,
  required int tBindingDoneUs,
  required int seedProjects,
}) async {
  if (seedProjects > 0) {
    _seedSyntheticProjects(profileDir, seedProjects);
  }

  // Use a SqliteCacheService subclass/wrapper? No, pre-seed override directory
  // via a tiny custom wrapper that redirects init() to profileDir so the real
  // AppRootShell.initializeApp() runs SQLite open + migrations + discovery live.
  final cache = _IsolatedSqliteCacheService(profileDir);
  final observer = _StartupProviderObserver();

  final container = ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
    ],
    observers: [observer],
  );

  int? firstFramePostUs;
  int? firstFrameRasterUs;
  double? firstFrameBuildMs;
  double? firstFrameRasterMs;

  void onTimings(List<FrameTiming> timings) {
    if (firstFrameRasterUs == null && timings.isNotEmpty) {
      firstFrameRasterUs = DateTime.now().microsecondsSinceEpoch;
      firstFrameBuildMs =
          _r(timings.first.buildDuration.inMicroseconds / 1000.0);
      firstFrameRasterMs =
          _r(timings.first.rasterDuration.inMicroseconds / 1000.0);
    }
  }

  SchedulerBinding.instance.addTimingsCallback(onTimings);
  SchedulerBinding.instance.addPostFrameCallback((_) {
    firstFramePostUs ??= DateTime.now().microsecondsSinceEpoch;
  });

  final tRunAppUs = DateTime.now().microsecondsSinceEpoch;
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const VexumiApp(),
    ),
  );

  // Wait until AppRootShell's microtask finishes initializeApp() + scheduler.start()
  // and first frame is rasterized.
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  int? tReadyUs;
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final sched = container.read(publishSchedulerProvider);
    final proj = container.read(projectProvider);
    final hasSeed = seedProjects == 0 || proj.recentProjects.length >= seedProjects;
    if (firstFramePostUs != null &&
        firstFrameRasterUs != null &&
        sched.active &&
        hasSeed) {
      tReadyUs = DateTime.now().microsecondsSinceEpoch;
      break;
    }
  }
  SchedulerBinding.instance.removeTimingsCallback(onTimings);

  // Wait 300ms for scheduler's initial tick (credentialsLoaded) to settle.
  await Future<void>.delayed(const Duration(milliseconds: 350));
  final memAfterLaunch = _sampleMem();
  final recentCount = container.read(projectProvider).recentProjects.length;
  final engineLoaded =
      observer.added.any((s) => s.contains('EngineController'));
  final credsLoaded =
      observer.added.any((s) => s.contains('PlatformIntegrationsState'));
  final aiLoaded = observer.added.any((s) => s.contains('VexumiAiState'));

  container.dispose();
  cache.dispose();

  double ms(int? t) => t == null ? -1.0 : _r((t - launchUs) / 1000.0);

  return {
    'mode': 'startup',
    'seedProjects': seedProjects,
    'recentProjectsLoaded': recentCount,
    'osToMainMs': ms(tMainEntryUs),
    'bindingInitMs': _r((tBindingDoneUs - tMainEntryUs) / 1000.0),
    'launchToRunAppMs': ms(tRunAppUs),
    'launchToFirstFramePostCbMs': ms(firstFramePostUs),
    'launchToFirstFrameRasterMs': ms(firstFrameRasterUs),
    'launchToReadyMs': ms(tReadyUs),
    'firstFrameBuildMs': firstFrameBuildMs ?? -1.0,
    'firstFrameRasterMs': firstFrameRasterMs ?? -1.0,
    'engineCreatedOnMainMenu': engineLoaded,
    'platformIntegrationsCreatedOnStartup': credsLoaded,
    'aiProviderCreatedOnStartup': aiLoaded,
    'providersInitializedAtStartup': observer.added.toList()..sort(),
    'memoryAfterLaunch': memAfterLaunch,
  };
}

Future<Map<String, Object?>> _runStartupPhases({
  required String profileDir,
  required int launchUs,
  required int tMainEntryUs,
  required int tBindingDoneUs,
  required int seedProjects,
}) async {
  if (seedProjects > 0) {
    _seedSyntheticProjects(profileDir, seedProjects);
  }
  final sw = Stopwatch();

  final cache = SqliteCacheService();
  sw.start();
  await cache.init(overrideDirectory: profileDir);
  final sqliteInitMs = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  final recent = cache.getRecentProjects();
  final getRecent1Ms = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  final recent2 = cache.getRecentProjects();
  final getRecent2Ms = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  final folders = cache.getProjectFolders();
  final getFoldersMs = _r(sw.elapsedMicroseconds / 1000.0);

  final repo = ProjectRepository(cache);
  sw
    ..reset()
    ..start();
  await repo.checkCrashRecoveryCandidate();
  final crashCheckMs = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  await repo.markSessionActive();
  final markSessionMs = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  buildVexumiTheme(
      themeMode: AppThemeMode.dark, fontFamily: AppFontFamily.googleSans);
  final buildThemeMs = _r(sw.elapsedMicroseconds / 1000.0);

  final memBeforeEngine = _sampleMem();
  sw
    ..reset()
    ..start();
  final engine = EngineController(
      initialWidth: 1280, initialHeight: 720, cacheBudgetMb: 256);
  final engineCreateMs = _r(sw.elapsedMicroseconds / 1000.0);
  final memAfterEngine = _sampleMem();

  final container = ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      engineControllerProvider.overrideWithValue(engine),
    ],
  );

  sw
    ..reset()
    ..start();
  final sched = container.read(publishSchedulerProvider.notifier);
  sched.start();
  final schedStartMs = _r(sw.elapsedMicroseconds / 1000.0);

  sw
    ..reset()
    ..start();
  await container.read(platformIntegrationsProvider.notifier).credentialsLoaded;
  final credsLoadMs = _r(sw.elapsedMicroseconds / 1000.0);

  final memAfterCreds = _sampleMem();

  await sched.stop();
  container.dispose();
  engine.dispose();
  cache.dispose();

  return {
    'mode': 'startup_phases',
    'seedProjects': seedProjects,
    'recentCount': recent.length,
    'recentCount2': recent2.length,
    'folderCount': folders.length,
    'osToMainMs': _r((tMainEntryUs - launchUs) / 1000.0),
    'bindingInitMs': _r((tBindingDoneUs - tMainEntryUs) / 1000.0),
    'sqliteInitMs': sqliteInitMs,
    'getRecentProjects1stMs': getRecent1Ms,
    'getRecentProjects2ndMs': getRecent2Ms,
    'getProjectFoldersMs': getFoldersMs,
    'crashRecoveryCheckMs': crashCheckMs,
    'markSessionActiveMs': markSessionMs,
    'buildThemeMs': buildThemeMs,
    'engineCreateMs': engineCreateMs,
    'publishSchedulerStartMs': schedStartMs,
    'credentialsLoadedMs': credsLoadMs,
    'memBeforeEngine': memBeforeEngine,
    'memAfterEngine': memAfterEngine,
    'memAfterCreds': memAfterCreds,
  };
}

class _IsolatedSqliteCacheService extends SqliteCacheService {
  _IsolatedSqliteCacheService(this._dir);
  final String _dir;

  @override
  Future<void> init({String? overrideDirectory}) =>
      super.init(overrideDirectory: overrideDirectory ?? _dir);
}

Future<Map<String, Object?>> _runRamSuite({
  required String profileDir,
  required String src1080,
  required String src4k,
  int cycleCount = 5,
}) async {
  final cache = _IsolatedSqliteCacheService(profileDir);
  await cache.init();
  cache.saveSetting('autosave_enabled', 'false');
  cache.saveSetting('ai_disabled', 'true');
  cache.saveSetting('font_family', AppFontFamily.googleSans.name);

  final container = ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
    ],
  );

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const VexumiApp(),
    ),
  );

  await _delayFrames(25);
  await Future<void>.delayed(const Duration(milliseconds: 600));
  final stages = <String, Object?>{};
  stages['1_after_launch_main_menu'] = _sampleMem();

  Future<void> openProject({
    required String name,
    required int width,
    required int height,
    required String videoPath,
    required int clipCount,
    int clipDurationUs = 1000000,
    bool withFx = false,
  }) async {
    final proj = container.read(projectProvider.notifier);
    proj.newProject(asDraft: true);
    proj.updateProjectSettings(
      name: name,
      width: width,
      height: height,
      fps: const FrameRate(60, 1),
    );
    if (videoPath.isNotEmpty && File(videoPath).existsSync()) {
      final imported = await proj.importMediaFiles([videoPath]);
      await proj.waitForPendingVisualTasks();
      if (imported.isNotEmpty) {
        final asset = imported.first;
        for (var i = 0; i < clipCount; i++) {
          proj.addAssetToTimeline(asset, startUs: i * clipDurationUs);
          if (clipDurationUs < asset.durationUs) {
            final lastId = container.read(playbackProvider).selectedClipId;
            final lastClip =
                container.read(projectProvider).project.clipById(lastId);
            if (lastClip != null) {
              proj.updateClip(lastClip.copyWith(
                durationUs: clipDurationUs,
                sourceInUs: (i * clipDurationUs) %
                    (asset.durationUs > clipDurationUs
                        ? asset.durationUs - clipDurationUs
                        : 1),
              ));
            }
          }
        }
      }
      if (withFx) {
        final first = container
            .read(projectProvider)
            .project
            .clips
            .where((c) => c.kind == ClipKind.video)
            .firstOrNull;
        if (first != null) {
          proj.updateClip(first.copyWith(
            effects: const ClipEffects(
                brightness: 0.05, contrast: 1.1, saturation: 1.1),
          ));
        }
      }
    }
    proj.addTextClip(content: 'QA RAM Overlay $name', startUs: 0);
    container.read(playbackProvider.notifier).seekUs(200000, immediate: true);
    await _delayFrames(15);
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }

  Future<Map<String, Object?>> measurePlayback(
      int durationMs, PreviewQuality quality) async {
    container.read(settingsProvider.notifier).setPreviewQuality(quality);
    await _delayFrames(8);
    final pb = container.read(playbackProvider.notifier);
    final eng = container.read(engineControllerProvider);
    pb.seekUs(0, immediate: true);
    await _delayFrames(6);
    final before = eng.readPlaybackState();

    final wsList = <double>[];
    final privList = <double>[];
    final dartList = <double>[];
    pb.play();
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < durationMs) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final m = _sampleMem();
      wsList.add(m['wsMb'] as double);
      privList.add(m['privMb'] as double);
      dartList.add(m['dartRssMb'] as double);
    }
    pb.pause();
    await _delayFrames(6);
    final after = eng.readPlaybackState();

    double maxOf(List<double> l) =>
        l.isEmpty ? 0.0 : l.reduce((a, b) => a > b ? a : b);
    double tailAvg(List<double> l) {
      if (l.isEmpty) return 0.0;
      final tail = l.length > 8 ? l.sublist(l.length - 8) : l;
      return _r(tail.reduce((a, b) => a + b) / tail.length);
    }

    return {
      'quality': quality.label,
      'previewWidth': after.previewWidth,
      'previewHeight': after.previewHeight,
      'hwDecodeActive': after.hwDecodeActive,
      'gpuAccelerated': after.gpuAccelerated,
      'durationMs': durationMs,
      'framesRendered': after.framesRendered - before.framesRendered,
      'droppedFrames': after.droppedFrames - before.droppedFrames,
      'wsPeakMb': maxOf(wsList),
      'wsSustainedMb': tailAvg(wsList),
      'privPeakMb': maxOf(privList),
      'privSustainedMb': tailAvg(privList),
      'dartPeakMb': maxOf(dartList),
      'endSnapshot': _sampleMem(),
    };
  }

  Future<Map<String, Object?>> measureExportInApp({
    required int width,
    required int height,
    required int bitrateKbps,
    required String fileName,
  }) async {
    final outPath = p.join(profileDir, fileName);
    final exp = container.read(exportProvider.notifier);
    exp.resetStatus();
    final ok = exp.startExport(ExportConfig(
      outputPath: outPath,
      width: width,
      height: height,
      fps: const FrameRate(60, 1),
      videoBitrateKbps: bitrateKbps,
    ));
    if (!ok) {
      return {'error': 'startExport failed'};
    }
    final wsList = <double>[];
    final privList = <double>[];
    final sw = Stopwatch()..start();
    while (true) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final m = _sampleMem();
      wsList.add(m['wsMb'] as double);
      privList.add(m['privMb'] as double);
      final st = container.read(exportProvider);
      if (!st.isRunning) break;
    }
    sw.stop();
    final finalSt = container.read(exportProvider);
    try {
      File(outPath).deleteSync();
    } catch (_) {}
    double maxOf(List<double> l) =>
        l.isEmpty ? 0.0 : l.reduce((a, b) => a > b ? a : b);
    return {
      'state': finalSt.state,
      'encoder': finalSt.selectedEncoder,
      'frames': finalSt.totalFrames,
      'wallMs': sw.elapsedMilliseconds,
      'wsPeakMb': maxOf(wsList),
      'privPeakMb': maxOf(privList),
      'afterExport': _sampleMem(),
    };
  }

  // 2. Open 200-clip 1080p60 project
  await openProject(
    name: 'QA 200 Clips 1080p',
    width: 1920,
    height: 1080,
    videoPath: src1080,
    clipCount: 200,
    clipDurationUs: 1000000,
  );
  stages['2_after_open_200clips_1080p'] = _sampleMem();

  // 3. Playback 1080p60 1/2 (10s) and Full (10s)
  stages['3_playback_1080p_half'] =
      await measurePlayback(10000, PreviewQuality.half);
  stages['4_playback_1080p_full'] =
      await measurePlayback(10000, PreviewQuality.full);

  // 4. Close project -> check leak / retention
  await container.read(projectProvider.notifier).returnToMainMenu();
  await _delayFrames(15);
  await Future<void>.delayed(const Duration(seconds: 2));
  stages['5_after_close_1080p_project'] = _sampleMem();

  // 5. Open 4K60 project (2s clip for export, 10s video source for playback)
  await openProject(
    name: 'QA 4K60',
    width: 3840,
    height: 2160,
    videoPath: src4k,
    clipCount: 1,
    clipDurationUs: 10000000,
    withFx: true,
  );
  stages['6_after_open_4k'] = _sampleMem();
  stages['7_playback_4k_half'] =
      await measurePlayback(10000, PreviewQuality.half);
  stages['8_playback_4k_full'] =
      await measurePlayback(6000, PreviewQuality.full);

  // Trim 4K clip to 2s so in-app 4K export finishes within ~45s while still hitting full peak RAM.
  final first4k = container
      .read(projectProvider)
      .project
      .clips
      .where((c) => c.kind == ClipKind.video)
      .firstOrNull;
  if (first4k != null) {
    container
        .read(projectProvider.notifier)
        .updateClip(first4k.copyWith(durationUs: 2000000));
  }
  final text4k = container
      .read(projectProvider)
      .project
      .clips
      .where((c) => c.kind == ClipKind.text)
      .firstOrNull;
  if (text4k != null) {
    container
        .read(projectProvider.notifier)
        .updateClip(text4k.copyWith(durationUs: 2000000));
  }

  // 6. Export while editor is open (1080p and 4K)
  stages['9_export_1080p_from_4k_editor'] = await measureExportInApp(
    width: 1920,
    height: 1080,
    bitrateKbps: 8000,
    fileName: 'qa_inapp_1080p.mp4',
  );
  stages['10_export_4k_from_4k_editor'] = await measureExportInApp(
    width: 3840,
    height: 2160,
    bitrateKbps: 25000,
    fileName: 'qa_inapp_4k.mp4',
  );

  // 7. Close 4K project -> check retention
  await container.read(projectProvider.notifier).returnToMainMenu();
  await _delayFrames(15);
  await Future<void>.delayed(const Duration(seconds: 2));
  stages['11_after_close_4k_project'] = _sampleMem();

  // 8. Open/close 200-clip project Nx -> check cumulative leak
  final cycles = <Map<String, Object?>>[];
  for (var i = 1; i <= cycleCount; i++) {
    await openProject(
      name: 'Cycle $i',
      width: 1920,
      height: 1080,
      videoPath: src1080,
      clipCount: 200,
      clipDurationUs: 1000000,
    );
    final openMem = _sampleMem();
    await measurePlayback(2000, PreviewQuality.half);
    await container.read(projectProvider.notifier).returnToMainMenu();
    await _delayFrames(10);
    await Future<void>.delayed(const Duration(seconds: 1));
    final closeMem = _sampleMem();
    cycles.add({'cycle': i, 'afterOpen': openMem, 'afterClose': closeMem});
  }
  stages['12_open_close_cycles_200clips'] = cycles;

  container.dispose();
  cache.dispose();
  return {'mode': 'ram', 'stages': stages};
}

Future<void> _delayFrames(int count) async {
  for (var i = 0; i < count; i++) {
    final c = Completer<void>();
    SchedulerBinding.instance.addPostFrameCallback((_) => c.complete());
    SchedulerBinding.instance.ensureVisualUpdate();
    await c.future;
  }
}
