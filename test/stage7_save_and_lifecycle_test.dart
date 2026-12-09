import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';

/// Controllable fake EngineController so background thumbnail/waveform tasks
/// can be paused, failed, or resolved at exact lifecycle boundaries.
class _ControllableEngineController extends EngineController {
  _ControllableEngineController() : super(initialWidth: 640, initialHeight: 360);

  @override
  bool get isNativeReady => false;

  @override
  bool syncTimelineJson(String timelineJson) => true;

  @override
  void setPreviewResolution(int width, int height) {}

  @override
  void pause() {}

  @override
  void seekUs(int positionUs) {}

  Future<bool> Function(String filePath, int tsUs, int w, int h, String outPng)?
      onExtractThumbnail;

  Future<List<double>> Function(String filePath, int buckets)? onExtractWaveform;

  @override
  Future<ProbedMediaResult?> probeMediaAsync(String filePath) async {
    return const ProbedMediaResult(
      valid: true,
      type: MediaAssetType.video,
      durationUs: 4000000,
      width: 1280,
      height: 720,
      fpsNum: 30,
      fpsDen: 1,
      hasVideo: true,
      hasAudio: true,
      audioSampleRate: 48000,
      audioChannels: 2,
    );
  }

  @override
  Future<bool> extractThumbnailAsync(
    String filePath,
    int timestampUs,
    int width,
    int height,
    String outputPngPath,
  ) async {
    if (onExtractThumbnail != null) {
      return onExtractThumbnail!(
          filePath, timestampUs, width, height, outputPngPath);
    }
    await File(outputPngPath).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
    return true;
  }

  @override
  Future<List<double>> extractWaveformAsync(
    String filePath,
    int buckets,
  ) async {
    if (onExtractWaveform != null) {
      return onExtractWaveform!(filePath, buckets);
    }
    return List<double>.filled(buckets, 0.42);
  }
}

/// SqliteCacheService wrapper that can simulate a cache failure on
/// `recordRecentProject` to verify `.vxproj` persistence is decoupled from
/// auxiliary recent-projects cache errors.
class _FailingRecentCacheService extends SqliteCacheService {
  bool failRecordRecent = false;

  @override
  void recordRecentProject({
    required String id,
    required String name,
    required String filePath,
    String? createdAtIso,
    String? updatedAtIso,
    int width = 1920,
    int height = 1080,
    int fpsNum = 30,
    int fpsDen = 1,
    String? thumbnailPath,
    String? folderId,
  }) {
    if (failRecordRecent) {
      throw StateError('Simulated SQLite recent_projects failure');
    }
    super.recordRecentProject(
      id: id,
      name: name,
      filePath: filePath,
      createdAtIso: createdAtIso,
      updatedAtIso: updatedAtIso,
      width: width,
      height: height,
      fpsNum: fpsNum,
      fpsDen: fpsDen,
      thumbnailPath: thumbnailPath,
      folderId: folderId,
    );
  }
}

Future<ProviderContainer> _createTestContainer(
  Directory dataDir, {
  _ControllableEngineController? engine,
  SqliteCacheService? cache,
}) async {
  final cacheService = cache ?? SqliteCacheService();
  await cacheService.init(overrideDirectory: dataDir.path);
  final eng = engine ?? _ControllableEngineController();
  return ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cacheService),
      engineControllerProvider.overrideWithValue(eng),
      projectRepositoryProvider.overrideWithValue(ProjectRepository(cacheService)),
    ],
  );
}

File _createDummyVideo(Directory dir, String name) {
  final f = File(p.join(dir.path, name));
  f.writeAsBytesSync([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70]);
  return f;
}

void main() {
  group('P0: Save As & SQLite recent_projects conflict resolution', () {
    test(
        'Save As to new path, repeated Save As, overwrite existing path, reopen & app restart without SQLite conflicts',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p0_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final dataDir = Directory(p.join(tmp.path, 'appdata'));
      final container = await _createTestContainer(dataDir);
      final cache = container.read(sqliteCacheProvider);
      final notifier = container.read(projectProvider.notifier);

      // Create project and assign it to a folder to verify metadata preservation.
      await notifier.createAndOpenProject(name: 'Stage 7 Project');
      final folder = notifier.createFolder('Client Cuts');
      final projId = container.read(projectProvider).project.id;
      notifier.moveProjectToFolder(projId, folder.id);

      // Make an edit so project is dirty.
      notifier.addTextClip(content: 'Intro Title', startUs: 0);
      expect(container.read(projectProvider).isDirty, isTrue);

      // 1) First Save As to a new path (project already exists in recent_projects).
      final saveAsPath1 = p.join(tmp.path, 'custom_cut_v1.vxproj');
      final saved1 = await notifier.saveProject(saveAsPath: saveAsPath1);
      expect(saved1, isTrue);
      expect(File(saveAsPath1).existsSync(), isTrue);
      expect(container.read(projectProvider).project.filePath, saveAsPath1);
      expect(container.read(projectProvider).isDirty, isFalse);

      // Verify single consistent row in recent_projects & preserved folder_id.
      final recentsAfter1 = cache.getRecentProjects();
      final matching1 = recentsAfter1.where((r) => r.id == projId).toList();
      expect(matching1.length, 1);
      expect(matching1.first.filePath, saveAsPath1);
      expect(matching1.first.folderId, folder.id);

      // 2) Second Save As to another path.
      notifier.addTextClip(content: 'Second Title', startUs: 5000000);
      expect(container.read(projectProvider).isDirty, isTrue);
      final saveAsPath2 = p.join(tmp.path, 'custom_cut_v2.vxproj');
      final saved2 = await notifier.saveProject(saveAsPath: saveAsPath2);
      expect(saved2, isTrue);
      expect(File(saveAsPath2).existsSync(), isTrue);
      expect(container.read(projectProvider).project.filePath, saveAsPath2);
      expect(container.read(projectProvider).isDirty, isFalse);

      final recentsAfter2 = cache.getRecentProjects();
      final matching2 = recentsAfter2.where((r) => r.id == projId).toList();
      expect(matching2.length, 1);
      expect(matching2.first.filePath, saveAsPath2);
      expect(matching2.first.folderId, folder.id);

      // 3) Overwriting an existing file owned by another project must not fail UNIQUE(file_path).
      final otherPath = p.join(tmp.path, 'other_project.vxproj');
      cache.recordRecentProject(
        id: 'other-project-id',
        name: 'Other Project',
        filePath: otherPath,
      );
      final savedOverwrite = await notifier.saveProject(saveAsPath: otherPath);
      expect(savedOverwrite, isTrue);
      expect(container.read(projectProvider).project.filePath, otherPath);
      final recentsAfterOverwrite = cache.getRecentProjects();
      expect(
        recentsAfterOverwrite.where((r) => r.filePath == otherPath).length,
        1,
      );
      expect(
        recentsAfterOverwrite.firstWhere((r) => r.filePath == otherPath).id,
        projId,
      );

      // 4) Close and simulate app restart: open saved file, verify no conflict
      //    and verify discoverExistingProjects() does not clobber Save As path.
      await notifier.prepareForShutdown();
      container.dispose();
      cache.dispose();

      final restarted = await _createTestContainer(dataDir);
      addTearDown(() {
        final c = restarted.read(sqliteCacheProvider);
        restarted.dispose();
        c.dispose();
      });
      final restartedCache = restarted.read(sqliteCacheProvider);
      final restartedRecents = restartedCache.getRecentProjects();
      final restartedEntry =
          restartedRecents.where((r) => r.id == projId).toList();
      expect(restartedEntry.length, 1);
      expect(restartedEntry.first.filePath, otherPath);

      final restartedNotifier = restarted.read(projectProvider.notifier);
      await restartedNotifier.openProject(otherPath);
      expect(restarted.read(projectProvider).project.id, projId);
      expect(restarted.read(projectProvider).project.clips.length, 2);
      expect(restarted.read(projectProvider).isDirty, isFalse);
    });

    test('disk error keeps isDirty=true; auxiliary recent_projects failure does not fail save',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p0_err_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final dataDir = Directory(p.join(tmp.path, 'appdata'));
      final failingCache = _FailingRecentCacheService();
      final container =
          await _createTestContainer(dataDir, cache: failingCache);
      addTearDown(() {
        container.dispose();
        failingCache.dispose();
      });

      final notifier = container.read(projectProvider.notifier);
      await notifier.createAndOpenProject(name: 'Disk & Cache Test');
      notifier.addTextClip(content: 'Edit 1', startUs: 0);
      expect(container.read(projectProvider).isDirty, isTrue);

      // 1) Disk write error (trying to write to a path that is an existing directory).
      final existingDirAsFile = Directory(p.join(tmp.path, 'not_a_file_dir'))
        ..createSync();
      final diskOk =
          await notifier.saveProject(saveAsPath: existingDirAsFile.path);
      expect(diskOk, isFalse);
      expect(container.read(projectProvider).isDirty, isTrue);
      expect(container.read(projectProvider).errorBanner, isNotNull);

      // 2) Auxiliary cache failure AFTER .vxproj was written must still succeed.
      failingCache.failRecordRecent = true;
      final validPath = p.join(tmp.path, 'saved_despite_cache_error.vxproj');
      final cacheErrOk = await notifier.saveProject(saveAsPath: validPath);
      expect(cacheErrOk, isTrue);
      expect(File(validPath).existsSync(), isTrue);
      expect(container.read(projectProvider).isDirty, isFalse);
      expect(container.read(projectProvider).project.filePath, validPath);
    });
  });

  group('P1: Background visual tasks lifecycle & disposed Ref safety', () {
    test('closing/disposing during thumbnail extraction causes zero unhandled errors',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p1_th_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final thumbCompleter = Completer<bool>();
      var waveformCalled = false;
      final engine = _ControllableEngineController()
        ..onExtractThumbnail = (filePath, ts, w, h, outPng) async {
          final ok = await thumbCompleter.future;
          if (ok) {
            await File(outPng).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 1, 2]);
          }
          return ok;
        }
        ..onExtractWaveform = (filePath, buckets) async {
          waveformCalled = true;
          return List<double>.filled(buckets, 0.5);
        };

      final unhandled = <Object>[];
      await runZonedGuarded(() async {
        final container = await _createTestContainer(
          Directory(p.join(tmp.path, 'appdata')),
          engine: engine,
        );
        final cache = container.read(sqliteCacheProvider);
        final notifier = container.read(projectProvider.notifier);
        await notifier.createAndOpenProject(name: 'Close During Thumb');
        final vid = _createDummyVideo(tmp, 'clip1.mp4');

        await notifier.importMediaFiles([vid.path]);
        // Dispose container while thumbnail extraction is still suspended!
        container.dispose();
        thumbCompleter.complete(true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        cache.dispose();
      }, (err, st) {
        unhandled.add(err);
      });

      expect(unhandled, isEmpty,
          reason: 'Disposing during thumbnail extraction threw: $unhandled');
      expect(waveformCalled, isFalse,
          reason: 'Waveform extraction should be skipped after dispose');
    });

    test('closing/disposing during waveform extraction causes zero unhandled errors',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p1_wf_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final waveCompleter = Completer<List<double>>();
      final engine = _ControllableEngineController()
        ..onExtractWaveform = (filePath, buckets) => waveCompleter.future;

      final unhandled = <Object>[];
      await runZonedGuarded(() async {
        final container = await _createTestContainer(
          Directory(p.join(tmp.path, 'appdata')),
          engine: engine,
        );
        final cache = container.read(sqliteCacheProvider);
        final notifier = container.read(projectProvider.notifier);
        await notifier.createAndOpenProject(name: 'Close During Wave');
        final vid = _createDummyVideo(tmp, 'clip2.mp4');

        await notifier.importMediaFiles([vid.path]);
        // Let thumbnail finish and pause inside waveform extraction.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        container.dispose();
        waveCompleter.complete(List<double>.filled(160, 0.7));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        cache.dispose();
      }, (err, st) {
        unhandled.add(err);
      });

      expect(unhandled, isEmpty,
          reason: 'Disposing during waveform extraction threw: $unhandled');
    });

    test(
        'fast project switching ignores stale task results and never contaminates new project',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p1_sw_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final slowThumb = Completer<bool>();
      final engine = _ControllableEngineController()
        ..onExtractThumbnail = (filePath, ts, w, h, outPng) async {
          if (filePath.endsWith('projectA.mp4')) {
            final ok = await slowThumb.future;
            if (ok) {
              await File(outPng).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 1]);
            }
            return ok;
          }
          await File(outPng).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 2]);
          return true;
        };

      final container = await _createTestContainer(
        Directory(p.join(tmp.path, 'appdata')),
        engine: engine,
      );
      addTearDown(() {
        final c = container.read(sqliteCacheProvider);
        container.dispose();
        c.dispose();
      });

      final notifier = container.read(projectProvider.notifier);
      await notifier.createAndOpenProject(name: 'Project A');
      final vidA = _createDummyVideo(tmp, 'projectA.mp4');
      await notifier.importMediaFiles([vidA.path]);

      // Rapidly switch to Project B before Project A's thumbnail completes.
      await notifier.createAndOpenProject(name: 'Project B');
      final projBId = container.read(projectProvider).project.id;
      expect(container.read(projectProvider).project.assets, isEmpty);
      expect(container.read(projectProvider).isDirty, isFalse);

      // Now Project A's stale thumbnail completes.
      slowThumb.complete(true);
      await notifier.waitForPendingVisualTasks();

      // Project B must remain completely clean and untouched.
      expect(container.read(projectProvider).project.id, projBId);
      expect(container.read(projectProvider).project.assets, isEmpty);
      expect(container.read(projectProvider).isDirty, isFalse);
    });

    test('parallel imports for multiple files and decode errors handle cleanly without races',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p1_par_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final engine = _ControllableEngineController()
        ..onExtractThumbnail = (filePath, ts, w, h, outPng) async {
          if (filePath.endsWith('bad.mp4')) {
            // Simulate a failed decode that left a 0-byte file and threw.
            await File(outPng).writeAsBytes(const []);
            return false;
          }
          if (filePath.endsWith('throw.mp4')) {
            throw StateError('Simulated FFmpeg decode crash');
          }
          await Future<void>.delayed(
            Duration(milliseconds: filePath.endsWith('v1.mp4') ? 40 : 10),
          );
          await File(outPng).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 9, 9]);
          return true;
        }
        ..onExtractWaveform = (filePath, buckets) async {
          if (filePath.endsWith('throw.mp4')) {
            throw StateError('Simulated audio decode error');
          }
          if (filePath.endsWith('bad.mp4')) return const [];
          return List<double>.filled(
            buckets,
            filePath.endsWith('v1.mp4') ? 0.25 : 0.75,
          );
        };

      final container = await _createTestContainer(
        Directory(p.join(tmp.path, 'appdata')),
        engine: engine,
      );
      addTearDown(() {
        final c = container.read(sqliteCacheProvider);
        container.dispose();
        c.dispose();
      });

      final notifier = container.read(projectProvider.notifier);
      final cache = container.read(sqliteCacheProvider);
      await notifier.createAndOpenProject(name: 'Parallel Import');

      final v1 = _createDummyVideo(tmp, 'v1.mp4');
      final v2 = _createDummyVideo(tmp, 'v2.mp4');
      final bad = _createDummyVideo(tmp, 'bad.mp4');
      final throwing = _createDummyVideo(tmp, 'throw.mp4');

      await notifier.importMediaFiles([v1.path, v2.path, bad.path, throwing.path]);
      await notifier.waitForPendingVisualTasks();

      final assets = container.read(projectProvider).project.assets;
      expect(assets.length, 4);

      final a1 = assets.firstWhere((a) => a.name == 'v1.mp4');
      final a2 = assets.firstWhere((a) => a.name == 'v2.mp4');
      final aBad = assets.firstWhere((a) => a.name == 'bad.mp4');
      final aThrow = assets.firstWhere((a) => a.name == 'throw.mp4');

      expect(a1.thumbnailPath, isNotNull);
      expect(a1.waveformPeaks.first, closeTo(0.25, 1e-6));
      expect(a2.thumbnailPath, isNotNull);
      expect(a2.waveformPeaks.first, closeTo(0.75, 1e-6));

      // Failed decode must not attach thumbnail/waveform or leave a 0-byte PNG.
      expect(aBad.thumbnailPath, isNull);
      expect(aBad.waveformPeaks, isEmpty);
      expect(File(cache.thumbnailPathFor(aBad.id)).existsSync(), isFalse);
      expect(aThrow.thumbnailPath, isNull);
      expect(aThrow.waveformPeaks, isEmpty);
    });
  });

  group('P1: Derived visuals must not cause false dirty after Ctrl+S', () {
    test(
        'import -> Ctrl+S before visuals complete -> visuals finish -> dirty stays false -> user edit -> dirty true -> Ctrl+S -> dirty false',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_stage7_p1_dir_');
      addTearDown(() async {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final thumbGate = Completer<bool>();
      final waveGate = Completer<List<double>>();
      final engine = _ControllableEngineController()
        ..onExtractThumbnail = (filePath, ts, w, h, outPng) async {
          final ok = await thumbGate.future;
          if (ok) {
            await File(outPng).writeAsBytes([0x89, 0x50, 0x4E, 0x47, 7, 7]);
          }
          return ok;
        }
        ..onExtractWaveform = (filePath, buckets) => waveGate.future;

      final container = await _createTestContainer(
        Directory(p.join(tmp.path, 'appdata')),
        engine: engine,
      );
      addTearDown(() {
        final c = container.read(sqliteCacheProvider);
        container.dispose();
        c.dispose();
      });

      final notifier = container.read(projectProvider.notifier);
      await notifier.createAndOpenProject(name: 'Dirty Separation');
      final vid = _createDummyVideo(tmp, 'sample.mp4');

      // 1) Import video -> dirty becomes true; background visuals are pending.
      await notifier.importMediaFiles([vid.path]);
      expect(container.read(projectProvider).isDirty, isTrue);
      expect(
        container.read(projectProvider).project.assets.first.thumbnailPath,
        isNull,
      );

      // 2) Ctrl+S BEFORE background thumbnail/waveform finish.
      final saved1 = await notifier.saveProject();
      expect(saved1, isTrue);
      expect(container.read(projectProvider).isDirty, isFalse);

      // 3) Background thumbnail + waveform complete.
      thumbGate.complete(true);
      waveGate.complete(List<double>.filled(160, 0.6));
      await notifier.waitForPendingVisualTasks();

      // Derived visuals updated in state, but isDirty MUST remain false!
      final updatedAsset =
          container.read(projectProvider).project.assets.first;
      expect(updatedAsset.thumbnailPath, isNotNull);
      expect(updatedAsset.waveformPeaks, hasLength(160));
      expect(container.read(projectProvider).isDirty, isFalse);

      // 4) Real user edit (add clip to timeline) -> isDirty MUST become true.
      notifier.addAssetToTimeline(updatedAsset, startUs: 0);
      expect(container.read(projectProvider).isDirty, isTrue);

      // 5) Second Ctrl+S -> isDirty becomes false again and persists visuals.
      final saved2 = await notifier.saveProject();
      expect(saved2, isTrue);
      expect(container.read(projectProvider).isDirty, isFalse);
    });
  });
}
