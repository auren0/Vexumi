import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/native/vexumi_ffi_bindings.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

/// Writes a valid 24-bit uncompressed BMP image to [path].
Future<void> _writeTestBmp(String path, int width, int height) async {
  final rowBytes = ((width * 3 + 3) ~/ 4) * 4;
  final pixelSize = rowBytes * height;
  final fileSize = 54 + pixelSize;
  final data = ByteData(fileSize);
  data.setUint8(0, 0x42); // 'B'
  data.setUint8(1, 0x4D); // 'M'
  data.setUint32(2, fileSize, Endian.little);
  data.setUint32(10, 54, Endian.little);
  data.setUint32(14, 40, Endian.little);
  data.setInt32(18, width, Endian.little);
  data.setInt32(22, -height, Endian.little); // top-down
  data.setUint16(26, 1, Endian.little);
  data.setUint16(28, 24, Endian.little);
  data.setUint32(34, pixelSize, Endian.little);

  final bytes = data.buffer.asUint8List();
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final off = 54 + y * rowBytes + x * 3;
      bytes[off + 0] = (x * 255) ~/ width; // B
      bytes[off + 1] = (y * 255) ~/ height; // G
      bytes[off + 2] = 200; // R
    }
  }
  await File(path).writeAsBytes(bytes, flush: true);
}

/// Writes a valid 44100Hz 16-bit mono PCM WAV sine tone of [durationMs].
Future<void> _writeTestWav(String path, int durationMs) async {
  const sampleRate = 44100;
  final sampleCount = (sampleRate * durationMs) ~/ 1000;
  final dataBytes = sampleCount * 2;
  final buf = ByteData(44 + dataBytes);
  void writeTag(int off, String tag) {
    for (var i = 0; i < 4; i++) {
      buf.setUint8(off + i, tag.codeUnitAt(i));
    }
  }

  writeTag(0, 'RIFF');
  buf.setUint32(4, 36 + dataBytes, Endian.little);
  writeTag(8, 'WAVE');
  writeTag(12, 'fmt ');
  buf.setUint32(16, 16, Endian.little);
  buf.setUint16(20, 1, Endian.little); // PCM
  buf.setUint16(22, 1, Endian.little); // mono
  buf.setUint32(24, sampleRate, Endian.little);
  buf.setUint32(28, sampleRate * 2, Endian.little);
  buf.setUint16(32, 2, Endian.little);
  buf.setUint16(34, 16, Endian.little);
  writeTag(36, 'data');
  buf.setUint32(40, dataBytes, Endian.little);

  for (var i = 0; i < sampleCount; i++) {
    final s = (math.sin(2.0 * math.pi * 440.0 * i / sampleRate) * 16000).round();
    buf.setInt16(44 + i * 2, s, Endian.little);
  }
  await File(path).writeAsBytes(buf.buffer.asUint8List(), flush: true);
}

void main() {
  test('Dart FFI Engine probe, thumbnail, waveform, sync, MP4 export & proxy',
      () async {
    final hasNative = VexumiFfiBindings.tryOpen() != null;
    if (!hasNative) {
      markTestSkipped('vexumi_engine native library not present');
      return;
    }

    final tmpDir = await Directory.systemTemp.createTemp('vexumi_ffi_test_');
    addTearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    final bmpPath = p.join(tmpDir.path, 'frame.bmp');
    final wavPath = p.join(tmpDir.path, 'tone.wav');
    final thumbPath = p.join(tmpDir.path, 'thumb.png');
    final exportPath = p.join(tmpDir.path, 'rendered.mp4');
    final proxyPath = p.join(tmpDir.path, 'proxy.mp4');

    await _writeTestBmp(bmpPath, 320, 180);
    await _writeTestWav(wavPath, 1000);

    final engine = EngineController(initialWidth: 640, initialHeight: 360);
    addTearDown(engine.dispose);
    expect(engine.isNativeReady, true);

    final imgInfo = await engine.probeMediaAsync(bmpPath);
    expect(imgInfo, isNotNull);
    expect(imgInfo!.valid, true);
    expect(imgInfo.type, MediaAssetType.image);
    expect(imgInfo.width, 320);

    final wavInfo = await engine.probeMediaAsync(wavPath);
    expect(wavInfo, isNotNull);
    expect(wavInfo!.valid, true);
    expect(wavInfo.type, MediaAssetType.audio);
    expect(wavInfo.hasAudio, true);

    final thumbOk =
        await engine.extractThumbnailAsync(bmpPath, 0, 160, 90, thumbPath);
    expect(thumbOk, true);
    expect(File(thumbPath).lengthSync(), greaterThan(100));

    final peaks = await engine.extractWaveformAsync(wavPath, 32);
    expect(peaks.length, 32);
    expect(peaks.reduce(math.max), greaterThan(0.1));

    final project = VideoProject.createDefault(id: 'ffi-proj').copyWith(
      width: 640,
      height: 360,
      fps: FrameRate.fps30,
      assets: [
        MediaAsset(
          id: 'img1',
          name: 'frame.bmp',
          filePath: bmpPath,
          type: MediaAssetType.image,
          durationUs: 1000000,
          width: 320,
          height: 180,
          hasVideo: true,
        ),
        MediaAsset(
          id: 'aud1',
          name: 'tone.wav',
          filePath: wavPath,
          type: MediaAssetType.audio,
          durationUs: 1000000,
          hasAudio: true,
        ),
      ],
      clips: const [
        TimelineClip(
          id: 'c_img',
          trackId: 'v1',
          kind: ClipKind.image,
          name: 'BG',
          assetId: 'img1',
          timelineStartUs: 0,
          durationUs: 1000000,
        ),
        TimelineClip(
          id: 'c_txt',
          trackId: 't1',
          kind: ClipKind.text,
          name: 'Title',
          timelineStartUs: 100000,
          durationUs: 800000,
          textData: ClipTextData(content: 'FFI TEST'),
        ),
        TimelineClip(
          id: 'c_aud',
          trackId: 'a1',
          kind: ClipKind.audio,
          name: 'Audio',
          assetId: 'aud1',
          timelineStartUs: 0,
          durationUs: 1000000,
        ),
      ],
    );

    expect(engine.syncTimelineJson(project.toEngineTimelineJson()), true);

    final spec = '{"outputPath":"${exportPath.replaceAll('\\', '\\\\')}",'
        '"width":640,"height":360,"fpsNum":30,"fpsDen":1,'
        '"videoBitrateKbps":1200,"audioBitrateKbps":128,'
        '"timeline":${project.toEngineTimelineJson(overrideWidth: 640, overrideHeight: 360)}}';
    expect(engine.startExport(spec), true);

    late EngineExportProgress progress;
    for (var i = 0; i < 200; i++) {
      progress = engine.pollExport();
      if (!progress.isRunning) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    engine.cleanupExportJob();

    expect(progress.isCompleted, true, reason: progress.errorMessage);
    final outProbe = await engine.probeMediaAsync(exportPath);
    expect(outProbe, isNotNull);
    expect(outProbe!.valid, true);
    expect(outProbe.hasVideo, true);
    expect(outProbe.hasAudio, true);
    expect(outProbe.width, 640);

    // Also verify proxy generation on the exported MP4
    final proxyOk =
        await engine.generateProxyAsync(exportPath, proxyPath, maxHeight: 180);
    expect(proxyOk, true);
    final proxyProbe = await engine.probeMediaAsync(proxyPath);
    expect(proxyProbe!.height, 180);
  });

  test(
      'Regression: Live playback + Move Clip, Trim, Change Track, Undo/Redo, '
      'Rapid edits, Scrubbing after edit & Re-export after edits', () async {
    final hasNative = VexumiFfiBindings.tryOpen() != null;
    if (!hasNative) {
      markTestSkipped('vexumi_engine native library not present');
      return;
    }

    final tmpDir =
        await Directory.systemTemp.createTemp('vexumi_playback_edit_test_');
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmpDir.path);
    final engine =
        EngineController(initialWidth: 640, initialHeight: 360, cacheBudgetMb: 64);
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );

    addTearDown(() async {
      container.dispose();
      engine.dispose();
      cache.dispose();
      try {
        if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
      } catch (_) {}
    });

    // Generate a 2-second test video by exporting an initial synthetic timeline
    final bmpPath = p.join(tmpDir.path, 'src.bmp');
    final wavPath = p.join(tmpDir.path, 'src.wav');
    final srcMp4Path = p.join(tmpDir.path, 'source_video.mp4');
    final export1Path = p.join(tmpDir.path, 'export_v1.mp4');
    final export2Path = p.join(tmpDir.path, 'export_v2.mp4');

    await _writeTestBmp(bmpPath, 320, 180);
    await _writeTestWav(wavPath, 2000);

    final seedProj = VideoProject.createDefault(id: 'seed').copyWith(
      width: 640,
      height: 360,
      fps: FrameRate.fps30,
      assets: [
        MediaAsset(
          id: 'i1',
          name: 'src.bmp',
          filePath: bmpPath,
          type: MediaAssetType.image,
          durationUs: 2000000,
          width: 320,
          height: 180,
          hasVideo: true,
        ),
        MediaAsset(
          id: 'w1',
          name: 'src.wav',
          filePath: wavPath,
          type: MediaAssetType.audio,
          durationUs: 2000000,
          hasAudio: true,
        ),
      ],
      clips: const [
        TimelineClip(
          id: 'ci',
          trackId: 'v1',
          kind: ClipKind.image,
          name: 'BG',
          assetId: 'i1',
          timelineStartUs: 0,
          durationUs: 2000000,
        ),
        TimelineClip(
          id: 'ca',
          trackId: 'a1',
          kind: ClipKind.audio,
          name: 'Tone',
          assetId: 'w1',
          timelineStartUs: 0,
          durationUs: 2000000,
        ),
      ],
    );

    final seedSpec = '{"outputPath":"${srcMp4Path.replaceAll('\\', '\\\\')}",'
        '"width":640,"height":360,"fpsNum":30,"fpsDen":1,'
        '"videoBitrateKbps":1200,"audioBitrateKbps":128,'
        '"timeline":${seedProj.toEngineTimelineJson(overrideWidth: 640, overrideHeight: 360)}}';
    expect(engine.startExport(seedSpec), true);
    for (var i = 0; i < 200; i++) {
      final pr = engine.pollExport();
      if (!pr.isRunning) break;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    engine.cleanupExportJob();
    expect(File(srcMp4Path).existsSync(), true);

    // 1. Import video and place on timeline
    final projNotifier = container.read(projectProvider.notifier);
    final playbackNotifier = container.read(playbackProvider.notifier);
    projNotifier.newProject(name: 'Playback Edit Regression');

    final imported = await projNotifier.importMediaFiles([srcMp4Path]);
    expect(imported.length, 1);
    final videoAsset = imported.first;
    projNotifier.addAssetToTimeline(videoAsset, trackId: 'v1', startUs: 0);
    // Also place a second clip referencing the same video on track v2
    projNotifier.addAssetToTimeline(videoAsset, trackId: 'v2', startUs: 200000);

    final clipsBefore = container.read(projectProvider).project.clips;
    expect(clipsBefore.length, 2);
    final mainClipId = clipsBefore.first.id;
    final overlayClipId = clipsBefore.last.id;

    // Initial export before playback edits
    final spec1 = '{"outputPath":"${export1Path.replaceAll('\\', '\\\\')}",'
        '"width":640,"height":360,"fpsNum":30,"fpsDen":1,'
        '"videoBitrateKbps":1200,"audioBitrateKbps":128,'
        '"timeline":${container.read(projectProvider).project.toEngineTimelineJson(overrideWidth: 640, overrideHeight: 360)}}';
    expect(engine.startExport(spec1), true);
    late EngineExportProgress exp1;
    for (var i = 0; i < 200; i++) {
      exp1 = engine.pollExport();
      if (!exp1.isRunning) break;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    engine.cleanupExportJob();
    expect(exp1.isCompleted, true, reason: exp1.errorMessage);

    // 2. Start playback
    playbackNotifier.seekUs(100000);
    playbackNotifier.play();
    expect(container.read(playbackProvider).isPlaying, true);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    // 3. Playback + Move Clip
    projNotifier.moveClip(mainClipId, 'v1', 50000);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(projectProvider).project.clipById(mainClipId)!.timelineStartUs,
        50000);

    // 4. Playback + Trim Clip
    projNotifier.trimClip(
      mainClipId,
      newStartUs: 50000,
      newDurationUs: 1400000,
      newSourceInUs: 100000,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(projectProvider).project.clipById(mainClipId)!.durationUs,
        1400000);

    // 5. Playback + Change Track
    projNotifier.moveClip(overlayClipId, 'v1', 1500000);
    projNotifier.moveClip(mainClipId, 'v2', 50000);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(projectProvider).project.clipById(mainClipId)!.trackId,
        'v2');

    // 6. Playback + Undo / Redo
    projNotifier.undo();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(container.read(projectProvider).project.clipById(mainClipId)!.trackId,
        'v1');
    projNotifier.redo();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(container.read(projectProvider).project.clipById(mainClipId)!.trackId,
        'v2');

    // 7. Rapid consecutive changes during playback
    for (var i = 0; i < 15; i++) {
      final start = (i % 4) * 20000;
      final track = (i.isEven) ? 'v1' : 'v2';
      projNotifier.moveClip(mainClipId, track, start);
      final c = container.read(projectProvider).project.clipById(mainClipId)!;
      projNotifier.previewClipTransient(
        c.copyWith(
          effects: c.effects.copyWith(brightness: (i % 5) * 0.02),
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final midPlaySnap = engine.readPlaybackState();
    expect(midPlaySnap.framesRendered, greaterThan(0));
    playbackNotifier.pause();
    expect(container.read(playbackProvider).isPlaying, false);

    // 8. Scrubbing after editing
    final framesBeforeScrub = engine.readPlaybackState().framesRendered;
    for (final scrubUs in [0, 150000, 400000, 800000, 1200000, 300000]) {
      playbackNotifier.seekUs(scrubUs);
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    for (var w = 0;
        w < 10 &&
            engine.readPlaybackState().framesRendered <= framesBeforeScrub;
        w++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    final afterScrubSnap = engine.readPlaybackState();
    expect(afterScrubSnap.seekRequests, greaterThanOrEqualTo(6));
    expect(afterScrubSnap.framesRendered, greaterThan(framesBeforeScrub));
    expect(playbackNotifier.playheadUs.value, 300000);

    // 9. Re-export after changes
    projNotifier.deleteSelectedClips();
    projNotifier.trimClip(
      mainClipId,
      newStartUs: 0,
      newDurationUs: 1000000,
      newSourceInUs: 100000,
    );
    final editedProj = container.read(projectProvider).project;
    final spec2 = '{"outputPath":"${export2Path.replaceAll('\\', '\\\\')}",'
        '"width":640,"height":360,"fpsNum":30,"fpsDen":1,'
        '"videoBitrateKbps":1200,"audioBitrateKbps":128,'
        '"timeline":${editedProj.toEngineTimelineJson(overrideWidth: 640, overrideHeight: 360)}}';
    expect(engine.startExport(spec2), true);
    late EngineExportProgress exp2;
    for (var i = 0; i < 200; i++) {
      exp2 = engine.pollExport();
      if (!exp2.isRunning) break;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    engine.cleanupExportJob();
    expect(exp2.isCompleted, true, reason: exp2.errorMessage);

    final out2Probe = await engine.probeMediaAsync(export2Path);
    expect(out2Probe, isNotNull);
    expect(out2Probe!.valid, true);
    expect(out2Probe.hasVideo, true);
    expect(out2Probe.width, 640);
    expect(out2Probe.height, 360);
  });
}
