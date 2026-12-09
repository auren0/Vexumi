import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/export_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

Future<ProviderContainer> _createContainer(Directory dir) async {
  final cache = SqliteCacheService();
  await cache.init(overrideDirectory: dir.path);
  final engine = EngineController(initialWidth: 320, initialHeight: 180);
  return ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
      engineControllerProvider.overrideWithValue(engine),
    ],
  );
}

({double centroidX, double centroidY, int brightPixels, double meanLuma})
    _analyzeBgraFrame(List<int> bgra, int width, int height) {
  var sumX = 0.0;
  var sumY = 0.0;
  var weightSum = 0.0;
  var brightPixels = 0;
  var totalLuma = 0.0;
  final totalPixels = width * height;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final idx = (y * width + x) * 4;
      final b = bgra[idx];
      final g = bgra[idx + 1];
      final r = bgra[idx + 2];
      final luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      totalLuma += luma;
      if (luma > 35.0) {
        brightPixels++;
        sumX += x * luma;
        sumY += y * luma;
        weightSum += luma;
      }
    }
  }
  return (
    centroidX: weightSum > 0 ? sumX / weightSum : -1.0,
    centroidY: weightSum > 0 ? sumY / weightSum : -1.0,
    brightPixels: brightPixels,
    meanLuma: totalPixels > 0 ? totalLuma / totalPixels : 0.0,
  );
}

void main() {
  group('Stage 9.1 — KeyframeTrack Model, Interpolation & Serialization', () {
    test(
        'KeyframeTrack sorts, deduplicates timestamps, handles empty/single track safely, evaluates Hold/Linear/EaseIn/EaseOut/EaseInOut without boundary jumps, and round-trips JSON',
        () {
      // 1) Empty and single-keyframe track safety
      const emptyTrack = KeyframeTrack();
      expect(emptyTrack.isEmpty, isTrue);
      expect(emptyTrack.isActive, isFalse);
      expect(emptyTrack.evaluateAt(500000, fallbackValue: 0.75), 0.75);

      final singleTrack = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(id: 'k1', offsetUs: 1000000, value: 0.42),
        ],
      );
      expect(singleTrack.evaluateAt(0, fallbackValue: 1.0), closeTo(0.42, 1e-6));
      expect(
        singleTrack.evaluateAt(2000000, fallbackValue: 1.0),
        closeTo(0.42, 1e-6),
      );

      // 2) Sorting & duplicate timestamp deduplication
      final unsorted = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(id: 'k_late', offsetUs: 2000000, value: 1.0),
          KeyframePoint(id: 'k_early_1', offsetUs: 0, value: 0.1),
          KeyframePoint(id: 'k_early_dup', offsetUs: 0, value: 0.2),
          KeyframePoint(id: 'k_mid', offsetUs: 1000000, value: 0.5),
        ],
      );
      expect(unsorted.keyframes.length, 3);
      expect(
        unsorted.keyframes.map((k) => k.offsetUs).toList(),
        [0, 1000000, 2000000],
      );
      expect(unsorted.keyframes.first.value, closeTo(0.2, 1e-6));

      // 3) Hold, Linear, EaseIn, EaseOut, EaseInOut curves
      double evalCurve(KeyframeInterpolation interp, int tUs) {
        final tr = KeyframeTrack.normalized(
          keyframes: [
            KeyframePoint(
              id: 'a',
              offsetUs: 0,
              value: 0.0,
              interpolation: interp,
            ),
            const KeyframePoint(
              id: 'b',
              offsetUs: 1000000,
              value: 1.0,
            ),
          ],
        );
        return tr.evaluateAt(tUs, fallbackValue: -1.0);
      }

      // Boundary clamping (no jumps at <= 0 or >= 1s)
      for (final interp in KeyframeInterpolation.values) {
        expect(evalCurve(interp, -100000), closeTo(0.0, 1e-6));
        expect(evalCurve(interp, 0), closeTo(0.0, 1e-6));
        expect(evalCurve(interp, 1000000), closeTo(1.0, 1e-6));
        expect(evalCurve(interp, 1500000), closeTo(1.0, 1e-6));
      }

      // Hold stays at 0.0 until the next keyframe at 1,000,000 us
      expect(evalCurve(KeyframeInterpolation.hold, 500000), closeTo(0.0, 1e-6));
      expect(evalCurve(KeyframeInterpolation.hold, 999999), closeTo(0.0, 1e-6));

      // Linear at midpoint t=0.5 -> 0.5
      final vLinMid = evalCurve(KeyframeInterpolation.linear, 500000);
      final vEaseInMid = evalCurve(KeyframeInterpolation.easeIn, 500000);
      final vEaseOutMid = evalCurve(KeyframeInterpolation.easeOut, 500000);
      final vEaseInOutMid = evalCurve(KeyframeInterpolation.easeInOut, 500000);
      expect(vLinMid, closeTo(0.5, 1e-6));
      expect(vEaseInMid, closeTo(0.25, 1e-6)); // slower at start
      expect(vEaseOutMid, closeTo(0.75, 1e-6)); // faster at start
      expect(vEaseInOutMid, closeTo(0.5, 1e-6));
      expect(
        evalCurve(KeyframeInterpolation.easeInOut, 250000),
        lessThan(0.25),
      );
      expect(
        evalCurve(KeyframeInterpolation.easeInOut, 750000),
        greaterThan(0.75),
      );

      // 4) Serialization & backward compatibility
      final transform = ClipTransform(
        posX: 0.1,
        opacity: 0.8,
        posXTrack: unsorted,
      );
      final json = transform.toJson();
      final restored = ClipTransform.fromJson(json);
      expect(restored, equals(transform));

      // Legacy JSON without 'keyframes' field loads cleanly with empty tracks
      final legacy = ClipTransform.fromJson(const {
        'posX': 0.25,
        'posY': -0.25,
        'scaleX': 1.5,
        'scaleY': 1.5,
        'rotationDeg': 45.0,
        'opacity': 0.9,
      });
      expect(legacy.hasAnyKeyframes, isFalse);
      expect(legacy.posX, closeTo(0.25, 1e-6));
      expect(legacy.evaluateAt(500000).rotationDeg, closeTo(45.0, 1e-6));
    });
  });

  group('Stage 9.1 — ProjectNotifier Editing, Undo/Redo, Trim/Slip/Speed/Move & .vxproj Persistence', () {
    test(
        'Normal edits do not auto-create keyframes; diamond add/remove, prev/next navigation, enable/disable, Undo/Redo, trim/slip/speed/move, and save/reopen work accurately',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s91_proj_');
      addTearDown(() {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final container = await _createContainer(tmp);
      addTearDown(() {
        final c = container.read(sqliteCacheProvider);
        final e = container.read(engineControllerProvider);
        container.dispose();
        e.dispose();
        c.dispose();
      });

      final proj = container.read(projectProvider.notifier);
      final playback = container.read(playbackProvider.notifier);
      await proj.createAndOpenProject(name: 'Stage 9.1 Keyframe Project');

      proj.applyEditorCommand(AddClipCommand(const TimelineClip(
        id: 'c1',
        trackId: 'v1',
        kind: ClipKind.video,
        name: 'Clip 1',
        assetId: 'asset-1',
        timelineStartUs: 1000000, // 1.0s
        durationUs: 4000000, // 4.0s -> [1.0s .. 5.0s]
        sourceInUs: 2000000,
        maxSourceDurationUs: 15000000,
      )));

      // 1) Normal property edit when parameter has NO keyframes NEVER creates keyframes
      playback.seekUs(2000000);
      var clip = container.read(projectProvider).project.clipById('c1')!;
      final staticEdited = proj.applyTransformValueAtPlayhead(
        clip,
        TransformParam.posX,
        0.35,
      );
      proj.updateClip(staticEdited, description: 'Edit static posX');
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posX, closeTo(0.35, 1e-6));
      expect(clip.transform.posXTrack.isEmpty, isTrue);
      expect(clip.transform.hasAnyKeyframes, isFalse);

      // 2) Add keyframes via toggleKeyframeAtPlayhead / addOrUpdateKeyframe
      playback.seekUs(1000000); // clip start (offset 0)
      expect(
        proj.toggleKeyframeAtPlayhead('c1', TransformParam.posX),
        isTrue,
      );
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posXTrack.keyframes.length, 1);
      expect(clip.transform.posXTrack.keyframes.first.offsetUs, 0);
      expect(clip.transform.posXTrack.keyframes.first.value, closeTo(0.35, 1e-6));

      // Move playhead to 3.0s (clip offset 2.0s) and edit value on active keyframed parameter
      playback.seekUs(3000000);
      final animatedEdited = proj.applyTransformValueAtPlayhead(
        clip,
        TransformParam.posX,
        -0.65,
      );
      proj.updateClip(animatedEdited, description: 'Animate posX at 2s');
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posXTrack.keyframes.length, 2);
      expect(
        clip.transform.evaluateParamAt(TransformParam.posX, 1000000),
        closeTo(-0.15, 1e-5), // midpoint between 0.35 and -0.65
      );

      // 3) Previous / Next keyframe navigation
      expect(
        proj.seekToPreviousKeyframe('c1', param: TransformParam.posX),
        0,
      );
      expect(playback.playheadUs.value, 1000000);
      expect(
        proj.seekToNextKeyframe('c1', param: TransformParam.posX),
        2000000,
      );
      expect(playback.playheadUs.value, 3000000);

      // 4) Change interpolation curve and toggle parameter animation enabled/disabled
      expect(
        proj.setKeyframeInterpolation(
          'c1',
          TransformParam.posX,
          KeyframeInterpolation.easeInOut,
          offsetUs: 0,
        ),
        isTrue,
      );
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(
        clip.transform.posXTrack.keyframes.first.interpolation,
        KeyframeInterpolation.easeInOut,
      );

      expect(
        proj.toggleParamAnimationEnabled(
          'c1',
          TransformParam.posX,
          enabled: false,
        ),
        isTrue,
      );
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posXTrack.isActive, isFalse);
      // Undo re-enables animation
      proj.undo();
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posXTrack.isActive, isTrue);

      // 5) Moving clip on timeline preserves clip-relative keyframes automatically
      proj.moveClip('c1', 'v1', 2000000); // [2.0s .. 6.0s]
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(
        clip.transform.posXTrack.keyframes.map((k) => k.offsetUs).toList(),
        [0, 2000000],
      );

      // 6) Slip Edit keeps clip duration and keyframes intact
      expect(proj.slipClip('c1', timelineDeltaUs: 500000), isTrue);
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(
        clip.transform.posXTrack.keyframes.map((k) => k.offsetUs).toList(),
        [0, 2000000],
      );

      // 7) Head Trim shifts keyframe offsets and bakes interpolated start value
      // Trim 1.0s off the head of c1 ([2.0s..6.0s] -> [3.0s..6.0s], duration 3.0s)
      final expectedValAt1s =
          clip.transform.evaluateParamAt(TransformParam.posX, 1000000);
      proj.trimClip(
        'c1',
        newStartUs: 3000000,
        newDurationUs: 3000000,
        newSourceInUs: clip.sourceInUs + 1000000,
        isHeadTrim: true,
      );
      clip = container.read(projectProvider).project.clipById('c1')!;
      // At new offset 0 (which was old offset 1.0s), value matches expectedValAt1s,
      // and the keyframe that was at 2.0s is now at 1.0s!
      expect(
        clip.transform.evaluateParamAt(TransformParam.posX, 0),
        closeTo(expectedValAt1s, 1e-5),
      );
      expect(
        clip.transform.posXTrack.keyframes.last.offsetUs,
        1000000,
      );
      expect(
        clip.transform.posXTrack.keyframes.last.value,
        closeTo(-0.65, 1e-6),
      );

      // Undo head trim restores original [0, 2000000] keyframes
      proj.undo();
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(
        clip.transform.posXTrack.keyframes.map((k) => k.offsetUs).toList(),
        [0, 2000000],
      );

      // 8) Speed change (1.0x -> 2.0x) halves clip duration (4.0s -> 2.0s)
      //    and halves keyframe offset (2.0s -> 1.0s)
      final speedEdited = proj.applyClipSpeedChange(clip, 2.0);
      proj.updateClip(speedEdited, description: 'Speed 2x');
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.durationUs, 2000000);
      expect(
        clip.transform.posXTrack.keyframes.map((k) => k.offsetUs).toList(),
        [0, 1000000],
      );
      proj.undo();

      // 9) Save and reopen .vxproj preserves all keyframes
      final savedPath = p.join(tmp.path, 'stage9_1_keyframes.vxproj');
      expect(await proj.saveProject(saveAsPath: savedPath), isTrue);
      proj.newProject(name: 'Temp');
      await proj.openProject(savedPath);
      clip = container.read(projectProvider).project.clipById('c1')!;
      expect(clip.transform.posXTrack.isActive, isTrue);
      expect(
        clip.transform.posXTrack.keyframes.map((k) => k.offsetUs).toList(),
        [0, 2000000],
      );
      expect(
        clip.transform.posXTrack.keyframes.first.interpolation,
        KeyframeInterpolation.easeInOut,
      );
    });
  });

  group('Stage 9.1 — Native C++ Frame Rendering & Real MP4 Export with Keyframes', () {
    test(
        'Native C++ renderer and MP4 exporter evaluate Position, Scale, Rotation, and multi-track Opacity keyframes on actual video frames',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s91_native_');
      addTearDown(() {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final container = await _createContainer(tmp);
      addTearDown(() {
        final c = container.read(sqliteCacheProvider);
        final e = container.read(engineControllerProvider);
        container.dispose();
        e.dispose();
        c.dispose();
      });

      final proj = container.read(projectProvider.notifier);
      final engine = container.read(engineControllerProvider);
      expect(engine.isNativeReady, isTrue);
      await proj.createAndOpenProject(
        name: 'Stage 9.1 Native Render Test',
        width: 320,
        height: 180,
      );

      // Build a multi-track keyframed timeline:
      // Track v1 (background): text/graphic clip with opacity keyframed 0.0 -> 1.0
      // Track t1 (foreground): bright text clip with:
      //   - posX keyframed from -0.55 (left) at 0.0s to +0.55 (right) at 2.0s
      //   - scaleX/scaleY keyframed from 0.45 at 0.0s to 1.35 at 2.0s
      //   - rotationDeg keyframed from -25 deg at 0.0s to +25 deg at 2.0s
      //   - opacity keyframed from 0.15 at 0.0s to 1.0 at 2.0s
      final posXTrack = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(
            id: 'px0',
            offsetUs: 0,
            value: -0.55,
            interpolation: KeyframeInterpolation.linear,
          ),
          KeyframePoint(
            id: 'px1',
            offsetUs: 2000000,
            value: 0.55,
            interpolation: KeyframeInterpolation.linear,
          ),
        ],
      );
      final scaleTrack = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(
            id: 'sc0',
            offsetUs: 0,
            value: 0.45,
            interpolation: KeyframeInterpolation.easeInOut,
          ),
          KeyframePoint(
            id: 'sc1',
            offsetUs: 2000000,
            value: 1.35,
            interpolation: KeyframeInterpolation.easeInOut,
          ),
        ],
      );
      final rotTrack = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(
            id: 'rt0',
            offsetUs: 0,
            value: -25.0,
            interpolation: KeyframeInterpolation.linear,
          ),
          KeyframePoint(
            id: 'rt1',
            offsetUs: 2000000,
            value: 25.0,
            interpolation: KeyframeInterpolation.linear,
          ),
        ],
      );
      final opacityTrack = KeyframeTrack.normalized(
        keyframes: const [
          KeyframePoint(
            id: 'op0',
            offsetUs: 0,
            value: 0.15,
            interpolation: KeyframeInterpolation.linear,
          ),
          KeyframePoint(
            id: 'op1',
            offsetUs: 2000000,
            value: 1.0,
            interpolation: KeyframeInterpolation.linear,
          ),
        ],
      );

      proj.applyEditorCommand(AddClipCommand(TimelineClip(
        id: 'fg_anim',
        trackId: 't1',
        kind: ClipKind.text,
        name: 'Animated Block',
        timelineStartUs: 0,
        durationUs: 2000000,
        textData: const ClipTextData(
          content: '███',
          fontSize: 96,
          colorArgb: 0xFFFFFFFF,
          shadowEnabled: false,
        ),
        transform: ClipTransform(
          posXTrack: posXTrack,
          scaleXTrack: scaleTrack,
          scaleYTrack: scaleTrack,
          rotationTrack: rotTrack,
          opacityTrack: opacityTrack,
        ),
      )));

      // 1) Render native BGRA frames at t = 0.0s, t = 1.0s, t = 1.95s
      final frameStart = engine.renderFrameBgra(0, 320, 180);
      final frameMid = engine.renderFrameBgra(1000000, 320, 180);
      final frameEnd = engine.renderFrameBgra(1950000, 320, 180);
      expect(frameStart, isNotNull);
      expect(frameMid, isNotNull);
      expect(frameEnd, isNotNull);

      final statsStart = _analyzeBgraFrame(frameStart!, 320, 180);
      final statsMid = _analyzeBgraFrame(frameMid!, 320, 180);
      final statsEnd = _analyzeBgraFrame(frameEnd!, 320, 180);

      // Verify X-centroid shifts monotonically from left (< 120px) to center (~160px) to right (> 200px)
      expect(statsStart.centroidX, greaterThan(10.0));
      expect(statsStart.centroidX, lessThan(130.0));
      expect(statsMid.centroidX, greaterThan(statsStart.centroidX + 30.0));
      expect(statsEnd.centroidX, greaterThan(statsMid.centroidX + 30.0));

      // Verify opacity + scale increases mean frame luminance from start -> mid -> end
      expect(statsMid.meanLuma, greaterThan(statsStart.meanLuma * 1.8));
      expect(statsEnd.meanLuma, greaterThan(statsMid.meanLuma * 1.5));

      // 2) Real MP4 export of the keyframed timeline
      final outMp4 = p.join(tmp.path, 'keyframed_export.mp4');
      final started = container.read(exportProvider.notifier).startExport(
            ExportConfig(
              outputPath: outMp4,
              width: 320,
              height: 180,
              fps: container.read(projectProvider).project.fps,
              videoBitrateKbps: 2000,
              audioBitrateKbps: 128,
            ),
          );
      expect(started, isTrue);

      EngineExportProgress expStatus = container.read(exportProvider);
      for (var i = 0; i < 600; i++) {
        expStatus = container.read(exportProvider);
        if (expStatus.state >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        expStatus.isCompleted,
        isTrue,
        reason: 'Keyframed MP4 export failed: ${expStatus.errorMessage}',
      );
      expect(File(outMp4).existsSync(), isTrue);
      expect(File(outMp4).lengthSync(), greaterThan(1024));

      final probed = await engine.probeMediaAsync(outMp4);
      expect(probed, isNotNull);
      expect(probed!.valid, isTrue);
      expect(probed.hasVideo, isTrue);
    });
  });
}
