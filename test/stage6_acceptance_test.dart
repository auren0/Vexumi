import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/track.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/export_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_stage6_accept_');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmp.path);
    cache.saveSetting('ai_disabled', 'false');
    engine = EngineController(
      initialWidth: 640,
      initialHeight: 360,
      cacheBudgetMb: 64,
    );
  });

  tearDown(() async {
    engine.dispose();
    cache.dispose();
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {}
  });

  /// Helper that runs a real native MP4 export via [ExportNotifier] and awaits
  /// completion, returning the final [EngineExportProgress].
  Future<EngineExportProgress> runRealNativeExport(
    ProviderContainer container,
    ExportConfig config,
  ) async {
    final ok = container.read(exportProvider.notifier).startExport(config);
    expect(ok, isTrue, reason: 'Native export must start cleanly');
    for (var i = 0; i < 1200; i++) {
      final st = container.read(exportProvider);
      if (st.state >= 2) return st;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return container.read(exportProvider);
  }

  /// Generates a real 3-second H.264 + AAC MP4 file with visible colored/text
  /// frames and real synthesized audio using the native Vexumi engine.
  Future<String> generateRealTestVideoMp4(
    ProviderContainer container,
    String fileName, {
    required String labelText,
    int colorArgb = 0xFF38BDF8,
  }) async {
    final projNotifier = container.read(projectProvider.notifier);
    final aiNotifier = container.read(vexumiAiProvider.notifier);
    projNotifier.newProject(name: 'Seed_$fileName');

    // Synthesize a real 4-second WAV track so the generated MP4 has a real audio stream.
    final wavPath = await aiNotifier.ensureSynthesizedMusicFile(
      VexumiAiNotifier.builtInLicensedMusic.first,
      durationSec: 4,
    );

    final base = container.read(projectProvider).project;
    final audioAsset = MediaAsset(
      id: 'seed_audio_$fileName',
      name: 'seed.wav',
      filePath: wavPath,
      type: MediaAssetType.audio,
      durationUs: 4000000,
      hasVideo: false,
      hasAudio: true,
    );
    final tTrack = base.tracks.firstWhere((t) => t.kind == TrackKind.text);
    final aTrack = base.tracks.firstWhere((t) => t.kind == TrackKind.audio);

    projNotifier.applyProjectReplacement(
      base.copyWith(
        width: 1280,
        height: 720,
        fps: FrameRate.fps30,
        assets: [audioAsset],
        clips: [
          TimelineClip(
            id: 'seed_txt_1_$fileName',
            trackId: tTrack.id,
            kind: ClipKind.text,
            name: labelText,
            timelineStartUs: 0,
            durationUs: 1500000,
            textData: ClipTextData(
              content: '$labelText — Scene 1',
              fontSize: 72,
              colorArgb: colorArgb,
              strokeEnabled: true,
              strokeWidth: 3.0,
            ),
          ),
          TimelineClip(
            id: 'seed_txt_2_$fileName',
            trackId: tTrack.id,
            kind: ClipKind.text,
            name: '$labelText 2',
            timelineStartUs: 1500000,
            durationUs: 1500000,
            textData: const ClipTextData(
              content: 'ACTION SCENE 2!',
              fontSize: 84,
              colorArgb: 0xFFFFE600,
              strokeEnabled: true,
              strokeWidth: 4.0,
            ),
          ),
          TimelineClip(
            id: 'seed_aud_$fileName',
            trackId: aTrack.id,
            kind: ClipKind.audio,
            name: 'Seed Audio',
            assetId: audioAsset.id,
            timelineStartUs: 0,
            durationUs: 3000000,
            maxSourceDurationUs: 4000000,
            volume: 0.7,
          ),
        ],
      ),
      label: 'Seed video timeline',
    );

    final outPath = p.join(tmp.path, fileName);
    final exp = await runRealNativeExport(
      container,
      ExportConfig(
        outputPath: outPath,
        width: 1280,
        height: 720,
        fps: FrameRate.fps30,
        videoBitrateKbps: 3500,
      ),
    );
    expect(exp.isCompleted, isTrue,
        reason: 'Seed MP4 export failed: ${exp.errorMessage}');
    expect(File(outPath).existsSync(), isTrue);
    expect(File(outPath).lengthSync(), greaterThan(4096));
    return outPath;
  }

  test(
      'Stage 6 Acceptance: Real MP4 Save/Close/Reopen (no false recovery), Multi-track Playback & Profiling, AI Scene/Webcam/Single-Undo, and Real 16:9 + 9:16 + 1:1 Exports',
      () async {
    expect(engine.isNativeReady, isTrue,
        reason: 'Native vexumi_engine.dll must be loaded for Stage 6 acceptance');

    final repo = ProjectRepository(cache);
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(repo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    addTearDown(container.dispose);

    // -------------------------------------------------------------------------
    // Generate 2 real MP4 source videos (gameplay + separate webcam source)
    // -------------------------------------------------------------------------
    final gameplayMp4 = await generateRealTestVideoMp4(
      container,
      'gameplay_source.mp4',
      labelText: 'GAMEPLAY',
      colorArgb: 0xFF38BDF8,
    );
    final webcamMp4 = await generateRealTestVideoMp4(
      container,
      'webcam_source.mp4',
      labelText: 'WEBCAM',
      colorArgb: 0xFF22C55E,
    );

    // -------------------------------------------------------------------------
    // SECTION 2: Clean Save (Ctrl+S), Dirty Indicator, Clean Close, Reopen,
    //            No False Crash Recovery, Full Fidelity Check
    // -------------------------------------------------------------------------
    final projNotifier = container.read(projectProvider.notifier);
    projNotifier.newProject(name: 'Stage6 Acceptance Project');
    await repo.markSessionActive();

    final imported = await projNotifier.importMediaFiles([gameplayMp4]);
    expect(imported.length, 1);
    final gameAsset = imported.first;
    expect(gameAsset.hasVideo, isTrue);
    expect(gameAsset.hasAudio, isTrue);
    expect(gameAsset.durationUs, greaterThan(2500000));
    // Wait for background thumbnail/waveform extraction to finish so we can
    // complete the rest of the acceptance checks (note: background visual
    // extraction bumping isDirty after Ctrl+S is recorded as a P1 finding).
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // Add 2 clips from the same video file on 2 tracks + effects + text clip
    final v1 = container
        .read(projectProvider)
        .project
        .tracks
        .firstWhere((t) => t.kind == TrackKind.video);
    projNotifier.addTrack(TrackKind.video);
    final v2 = container
        .read(projectProvider)
        .project
        .tracks
        .lastWhere((t) => t.kind == TrackKind.video);
    final t1 = container
        .read(projectProvider)
        .project
        .tracks
        .firstWhere((t) => t.kind == TrackKind.text);

    projNotifier.addAssetToTimeline(gameAsset, trackId: v1.id, startUs: 0);
    projNotifier.addAssetToTimeline(gameAsset, trackId: v2.id, startUs: 500000);
    projNotifier.addTextClip(content: 'Stage 6 Subtitle', trackId: t1.id);

    final mainClip = container
        .read(projectProvider)
        .project
        .clips
        .firstWhere((c) => c.trackId == v1.id);
    projNotifier.updateClip(
      mainClip.copyWith(
        effects: const ClipEffects(contrast: 1.15, saturation: 1.12),
      ),
    );
    expect(container.read(projectProvider).isDirty, isTrue);

    // Ctrl+S Save (default project path) + verify pending visuals do not re-dirty
    final savedOk = await projNotifier.saveProject();
    expect(savedOk, isTrue,
        reason: 'saveProject failed: ${container.read(projectProvider).errorBanner}');
    expect(container.read(projectProvider).isDirty, isFalse);
    await projNotifier.waitForPendingVisualTasks();
    expect(container.read(projectProvider).isDirty, isFalse,
        reason: 'Derived thumbnail/waveform completion must not re-dirty saved project');

    // Stage 7 P0 regression: Save As to a brand-new path must not trigger SQLite UNIQUE conflict
    final savePath = p.join(tmp.path, 'stage6_saved_as.vxproj');
    final saveAsOk = await projNotifier.saveProject(saveAsPath: savePath);
    expect(saveAsOk, isTrue,
        reason: 'Save As failed: ${container.read(projectProvider).errorBanner}');
    expect(File(savePath).existsSync(), isTrue);
    expect(container.read(projectProvider).project.filePath, savePath);
    expect(container.read(projectProvider).isDirty, isFalse);

    // Simulate clean application shutdown
    await repo.clearSessionActive();

    // Simulate fresh application restart with a new ProviderContainer
    final restartedContainer = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(repo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    addTearDown(restartedContainer.dispose);

    // Verify NO false crash recovery prompt after clean exit!
    final recovery = await repo.checkCrashRecovery();
    expect(recovery, isNull,
        reason: 'Clean close after Ctrl+S must NOT trigger false crash recovery');

    // Open saved project and verify all tracks, effects, text, and media
    await restartedContainer
        .read(projectProvider.notifier)
        .openProject(savePath);
    expect(restartedContainer.read(projectProvider).errorBanner, isNull);
    final reopenedProj = restartedContainer.read(projectProvider).project;
    expect(reopenedProj.assets.length, 1);
    expect(reopenedProj.tracks.where((t) => t.kind == TrackKind.video).length,
        greaterThanOrEqualTo(2));
    expect(reopenedProj.clips.where((c) => c.kind == ClipKind.video).length, 2);
    expect(reopenedProj.clips.where((c) => c.kind == ClipKind.text).length, 1);
    final reopenedMainClip =
        reopenedProj.clips.firstWhere((c) => c.trackId == v1.id);
    expect(reopenedMainClip.effects.contrast, closeTo(1.15, 0.001));
    expect(reopenedMainClip.effects.saturation, closeTo(1.12, 0.001));

    // -------------------------------------------------------------------------
    // SECTION 1: Stability & Profiling (Playback + Move + Trim + Undo/Redo + Scrub)
    // -------------------------------------------------------------------------
    final playback = restartedContainer.read(playbackProvider.notifier);
    final rProjNotifier = restartedContainer.read(projectProvider.notifier);
    final memStart = ProcessInfo.currentRss;

    playback.play();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    rProjNotifier.moveClip(reopenedMainClip.id, v1.id, 200000);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    rProjNotifier.trimClip(
      reopenedMainClip.id,
      newStartUs: 200000,
      newDurationUs: 2200000,
      newSourceInUs: 100000,
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    rProjNotifier.rippleTrimClip(
      reopenedMainClip.id,
      newStartUs: 200000,
      newDurationUs: 1800000,
      newSourceInUs: 100000,
      isHeadTrim: false,
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    rProjNotifier.undo();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    rProjNotifier.undo();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    rProjNotifier.redo();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    playback.pause();

    final perfSnap = engine.readPlaybackState();
    final memAfter = ProcessInfo.currentRss;
    // ignore: avoid_print
    print(
      'STAGE6_PERF: framesRendered=${perfSnap.framesRendered} '
      'dropped=${perfSnap.droppedFrames} staleDropped=${perfSnap.staleFramesDropped} '
      'compositeUs=${perfSnap.lastCompositeUs} decodeUs=${perfSnap.lastDecodeUs} '
      'gpu=${perfSnap.gpuAccelerated} hwDecode=${perfSnap.hwDecodeActive} '
      'rssDeltaMB=${((memAfter - memStart) / (1024 * 1024)).toStringAsFixed(2)}',
    );
    expect(perfSnap.framesRendered, greaterThan(0));

    // -------------------------------------------------------------------------
    // SECTION 3: Vexumi AI on Real Video (Scene Changes + Separate Webcam +
    //            Embedded Webcam + Single Undo)
    // -------------------------------------------------------------------------
    final sceneDiffs =
        await engine.analyzeSceneChangesAsync(gameplayMp4, sampleCount: 15);
    expect(sceneDiffs, isNotEmpty);

    final aiNotifier = restartedContainer.read(vexumiAiProvider.notifier);
    // Test embedded webcam crop (single video source)
    aiNotifier.setWebcamConfig(const WebcamRegionConfig(
      sourcePreset: WebcamSourceRegionPreset.topRight,
      placementPreset: WebcamPlacementPreset.topSplit,
      allowSingleSourceExtraction: true,
    ));
    aiNotifier.applySmartReframing(
      aspect: TargetAspectPreset.vertical9x16,
      template: ReframeLayoutTemplate.gameWithWebcam,
    );
    final embeddedCamProj = restartedContainer.read(projectProvider).project;
    expect(embeddedCamProj.width, 1080);
    expect(embeddedCamProj.height, 1920);
    final embeddedCamTrack = embeddedCamProj.tracks
        .firstWhere((t) => t.kind == TrackKind.video && t.name.startsWith('Webcam'));
    final embeddedCamClips = embeddedCamProj.clips
        .where((c) => c.trackId == embeddedCamTrack.id)
        .toList();
    expect(embeddedCamClips, isNotEmpty);
    expect(embeddedCamClips.first.assetId, gameAsset.id);
    expect(embeddedCamClips.first.volume, 0.0);

    // Undo in one step
    rProjNotifier.undo();
    expect(restartedContainer.read(projectProvider).project.width, 1920);
    expect(restartedContainer.read(projectProvider).project.height, 1080);

    // Test separate webcam asset layout
    final camImported = await rProjNotifier.importMediaFiles([webcamMp4]);
    expect(camImported.length, 1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final camAsset = camImported.first;
    aiNotifier.applySmartReframing(
      aspect: TargetAspectPreset.vertical9x16,
      template: ReframeLayoutTemplate.gameWithWebcam,
    );
    final sepCamProj = restartedContainer.read(projectProvider).project;
    final sepCamTrack = sepCamProj.tracks
        .firstWhere((t) => t.kind == TrackKind.video && t.name.startsWith('Webcam'));
    final sepCamClips =
        sepCamProj.clips.where((c) => c.trackId == sepCamTrack.id).toList();
    expect(sepCamClips, isNotEmpty);
    expect(sepCamClips.first.assetId, camAsset.id);

    // Verify saving after AI editing clears dirty cleanly
    expect(restartedContainer.read(projectProvider).isDirty, isTrue);
    final savedAfterAi = await rProjNotifier.saveProject();
    expect(savedAfterAi, isTrue);
    expect(restartedContainer.read(projectProvider).isDirty, isFalse);
    await rProjNotifier.waitForPendingVisualTasks();
    expect(restartedContainer.read(projectProvider).isDirty, isFalse);

    // -------------------------------------------------------------------------
    // SECTION 5: Real MP4 Exports (1920x1080, 1080x1920, 1080x1080) with
    //            Multiple Tracks, Subtitles, Webcam, and Effects
    // -------------------------------------------------------------------------
    final exportCases = <(String, int, int)>[
      ('export_16x9_1920x1080.mp4', 1920, 1080),
      ('export_9x16_1080x1920.mp4', 1080, 1920),
      ('export_1x1_1080x1080.mp4', 1080, 1080),
    ];

    for (final (fileName, targetW, targetH) in exportCases) {
      final outPath = p.join(tmp.path, fileName);
      final expRes = await runRealNativeExport(
        restartedContainer,
        ExportConfig(
          outputPath: outPath,
          width: targetW,
          height: targetH,
          fps: FrameRate.fps30,
          videoBitrateKbps: 6000,
        ),
      );
      expect(expRes.isCompleted, isTrue,
          reason: 'Export $fileName failed: ${expRes.errorMessage}');

      final probed = await engine.probeMediaAsync(outPath);
      expect(probed, isNotNull);
      expect(probed!.valid, isTrue);
      expect(probed.width, targetW);
      expect(probed.height, targetH);
      expect(probed.hasVideo, isTrue);
      expect(probed.hasAudio, isTrue);
      expect(probed.durationUs, greaterThan(1500000));

      // Extract a midpoint PNG frame to confirm non-corrupted, non-empty video frame
      final thumbPath = p.join(tmp.path, '${fileName}_mid.png');
      final thumbOk = await engine.extractThumbnailAsync(
        outPath,
        probed.durationUs ~/ 2,
        320,
        180,
        thumbPath,
      );
      expect(thumbOk, isTrue);
      final thumbSize = File(thumbPath).lengthSync();
      expect(thumbSize, greaterThan(1024),
          reason: 'Extracted midpoint frame from $fileName should not be blank');

      // ignore: avoid_print
      print(
        'STAGE6_EXPORT: $fileName -> ${probed.width}x${probed.height} '
        'fps=${probed.fpsNum}/${probed.fpsDen} dur=${(probed.durationUs / 1e6).toStringAsFixed(2)}s '
        'video=${probed.hasVideo} audio=${probed.hasAudio} '
        'sizeKB=${(File(outPath).lengthSync() / 1024).toStringAsFixed(1)} '
        'thumbBytes=$thumbSize encoder=${expRes.selectedEncoder}',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
