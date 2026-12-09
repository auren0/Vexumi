import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

Future<ProviderContainer> _createContainer(Directory dir) async {
  final cache = SqliteCacheService();
  await cache.init(overrideDirectory: dir.path);
  final engine = EngineController(initialWidth: 640, initialHeight: 360);
  return ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
      engineControllerProvider.overrideWithValue(engine),
    ],
  );
}

TimelineClip _clip({
  required String id,
  required String trackId,
  required int startUs,
  required int durationUs,
  ClipKind kind = ClipKind.video,
  String? assetId = 'asset-1',
  int sourceInUs = 0,
  int maxSourceDurationUs = 20000000,
  double speed = 1.0,
  String? linkedGroupId,
}) {
  return TimelineClip(
    id: id,
    trackId: trackId,
    kind: kind,
    name: id,
    assetId: assetId,
    timelineStartUs: startUs,
    durationUs: durationUs,
    sourceInUs: sourceInUs,
    maxSourceDurationUs: maxSourceDurationUs,
    speed: speed,
    linkedGroupId: linkedGroupId,
  );
}

void main() {
  group('Stage 8.2 — Slip Edit', () {
    test(
        'Slip Edit at normal speed (1.0) and speed != 1.0 shifts sourceInUs within source bounds without changing start or duration, syncs linked A/V, respects locked tracks, and undoes in 1 step',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s82_slip_');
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
      await proj.createAndOpenProject(name: 'Slip Edit Test');

      playback.setEditTool(TimelineEditTool.slip);
      expect(
        container.read(playbackProvider).editTool,
        TimelineEditTool.slip,
      );

      // 1) Normal speed (1.0) linked A/V pair: duration = 3s, sourceIn = 2s, maxSource = 8s.
      //    Used source = 3s -> valid sourceIn range is [0 .. 5s] (timeline delta in [-2s .. +3s]).
      final v1 = _clip(
        id: 'v1_clip',
        trackId: 'v1',
        startUs: 1000000,
        durationUs: 3000000,
        sourceInUs: 2000000,
        maxSourceDurationUs: 8000000,
        linkedGroupId: 'av-slip-1',
      );
      final a1 = _clip(
        id: 'a1_clip',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 1000000,
        durationUs: 3000000,
        sourceInUs: 2000000,
        maxSourceDurationUs: 8000000,
        linkedGroupId: 'av-slip-1',
      );
      proj.applyEditorCommand(AddClipCommand(v1));
      proj.applyEditorCommand(AddClipCommand(a1));

      // Slip by +1.5s -> sourceIn becomes 3.5s on both video and audio; start & duration stay 1s & 3s.
      expect(proj.slipClip('v1_clip', timelineDeltaUs: 1500000), isTrue);
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('v1_clip')!.timelineStartUs, 1000000);
      expect(cur.clipById('v1_clip')!.durationUs, 3000000);
      expect(cur.clipById('v1_clip')!.sourceInUs, 3500000);
      expect(cur.clipById('a1_clip')!.timelineStartUs, 1000000);
      expect(cur.clipById('a1_clip')!.durationUs, 3000000);
      expect(cur.clipById('a1_clip')!.sourceInUs, 3500000);

      // Clamp against upper media bound: request +10s -> clamps to maxAllowedSourceIn = 8s - 3s = 5s!
      expect(proj.slipClip('v1_clip', timelineDeltaUs: 10000000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1_clip')!.sourceInUs, 5000000);
      expect(cur.clipById('a1_clip')!.sourceInUs, 5000000);

      // Clamp against lower media bound (0): request -20s -> clamps to sourceIn = 0!
      expect(proj.slipClip('v1_clip', timelineDeltaUs: -20000000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1_clip')!.sourceInUs, 0);
      expect(cur.clipById('a1_clip')!.sourceInUs, 0);

      // Undo restores 5.0s, then 3.5s, then 2.0s in single steps
      proj.undo();
      expect(
        container.read(projectProvider).project.clipById('v1_clip')!.sourceInUs,
        5000000,
      );
      proj.undo();
      expect(
        container.read(projectProvider).project.clipById('v1_clip')!.sourceInUs,
        3500000,
      );
      proj.undo();
      expect(
        container.read(projectProvider).project.clipById('v1_clip')!.sourceInUs,
        2000000,
      );

      // 2) Speed != 1.0 (speed = 1.5x): timeline duration = 2s -> consumes 3s of source!
      //    maxSource = 6s, initial sourceIn = 1s -> maxAllowedSourceIn = 6s - 3s = 3s.
      final fastClip = _clip(
        id: 'fast_v2',
        trackId: 'v2',
        startUs: 0,
        durationUs: 2000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 6000000,
        speed: 1.5,
      );
      proj.applyEditorCommand(AddClipCommand(fastClip));

      // Slip by +1.0s timeline delta at 1.5x speed -> sourceIn advances by +1.5s (1.0s -> 2.5s)!
      expect(proj.slipClip('fast_v2', timelineDeltaUs: 1000000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('fast_v2')!.sourceInUs, 2500000);
      expect(cur.clipById('fast_v2')!.durationUs, 2000000);

      // Locked track blocks Slip Edit and sets errorBanner
      proj.toggleTrackLock('v2');
      expect(proj.slipClip('fast_v2', timelineDeltaUs: -500000), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
      expect(
        container.read(projectProvider).project.clipById('fast_v2')!.sourceInUs,
        2500000,
      );
    });
  });

  group('Stage 8.2 — Slide Edit', () {
    test(
        'Slide Edit moves middle clip between two neighbors, preserves sequence duration and linked A/V sync, clamps to neighbor source handles, blocks without neighbors, and undoes in 1 step',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s82_slide_');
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
      await proj.createAndOpenProject(name: 'Slide Edit Test');

      // Three contiguous linked A/V pairs:
      // Left:   [0..2s], sourceIn=0, maxSource=3.0s (can extend right by at most +1.0s!)
      // Center: [2..5s] (duration 3s, sourceIn=1s)
      // Right:  [5..8s] (duration 3s, sourceIn=0.8s, maxSource=6s -> can extend left by at most -0.8s!)
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'vL',
        trackId: 'v1',
        startUs: 0,
        durationUs: 2000000,
        sourceInUs: 0,
        maxSourceDurationUs: 3000000,
        linkedGroupId: 'grpL',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'aL',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 0,
        durationUs: 2000000,
        sourceInUs: 0,
        maxSourceDurationUs: 3000000,
        linkedGroupId: 'grpL',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'vC',
        trackId: 'v1',
        startUs: 2000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 6000000,
        linkedGroupId: 'grpC',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'aC',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 2000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 6000000,
        linkedGroupId: 'grpC',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'vR',
        trackId: 'v1',
        startUs: 5000000,
        durationUs: 3000000,
        sourceInUs: 800000,
        maxSourceDurationUs: 6000000,
        linkedGroupId: 'grpR',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'aR',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 5000000,
        durationUs: 3000000,
        sourceInUs: 800000,
        maxSourceDurationUs: 6000000,
        linkedGroupId: 'grpR',
      )));

      // 1) Attempting Slide Edit on first clip ('vL') or last clip ('vR') must be rejected with explanation
      expect(proj.slideClip('vL', timelineDeltaUs: 500000), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      expect(proj.slideClip('vR', timelineDeltaUs: -500000), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      // 2) Slide middle clip ('vC') right by +0.5s:
      //    vL/aL duration: 2.0s -> 2.5s
      //    vC/aC start: 2.0s -> 2.5s, duration: 3.0s (unchanged!), sourceIn: 1.0s (unchanged!)
      //    vR/aR start: 5.0s -> 5.5s, duration: 3.0s -> 2.5s, sourceIn: 0.8s -> 1.3s
      //    Total sequence duration remains 8.0s with zero gaps/overlaps!
      expect(proj.slideClip('vC', timelineDeltaUs: 500000), isTrue);
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('vL')!.timelineStartUs, 0);
      expect(cur.clipById('vL')!.durationUs, 2500000);
      expect(cur.clipById('aL')!.durationUs, 2500000);

      expect(cur.clipById('vC')!.timelineStartUs, 2500000);
      expect(cur.clipById('vC')!.durationUs, 3000000);
      expect(cur.clipById('vC')!.sourceInUs, 1000000);
      expect(cur.clipById('aC')!.timelineStartUs, 2500000);
      expect(cur.clipById('aC')!.durationUs, 3000000);

      expect(cur.clipById('vR')!.timelineStartUs, 5500000);
      expect(cur.clipById('vR')!.durationUs, 2500000);
      expect(cur.clipById('vR')!.sourceInUs, 1300000);
      expect(cur.clipById('aR')!.timelineStartUs, 5500000);
      expect(cur.clipById('aR')!.durationUs, 2500000);
      expect(cur.clipById('aR')!.sourceInUs, 1300000);
      expect(cur.totalDurationUs, 8000000);

      // 3) Single Undo restores all 6 clips to their initial positions
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('vL')!.durationUs, 2000000);
      expect(cur.clipById('vC')!.timelineStartUs, 2000000);
      expect(cur.clipById('vR')!.timelineStartUs, 5000000);
      expect(cur.clipById('vR')!.durationUs, 3000000);
      expect(cur.clipById('vR')!.sourceInUs, 800000);

      // 4) Source handle limit clamping:
      //    - Sliding right by +2.5s must clamp to +1.0s (since vL maxSource=3.0s, initial dur=2.0s)!
      expect(proj.slideClip('vC', timelineDeltaUs: 2500000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('vL')!.durationUs, 3000000);
      expect(cur.clipById('vC')!.timelineStartUs, 3000000);
      expect(cur.clipById('vR')!.timelineStartUs, 6000000);
      expect(cur.clipById('vR')!.durationUs, 2000000);
      expect(cur.totalDurationUs, 8000000);

      proj.undo();

      //    - Sliding left by -2.0s must clamp to -0.8s (since vR sourceIn=0.8s cannot go below 0)!
      expect(proj.slideClip('vC', timelineDeltaUs: -2000000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('vL')!.durationUs, 1200000);
      expect(cur.clipById('vC')!.timelineStartUs, 1200000);
      expect(cur.clipById('vR')!.timelineStartUs, 4200000);
      expect(cur.clipById('vR')!.durationUs, 3800000);
      expect(cur.clipById('vR')!.sourceInUs, 0);
      expect(cur.totalDurationUs, 8000000);
    });
  });

  group('Stage 8.2 — Roll Edit, Playback & Persistence', () {
    test(
        'Roll Edit moves shared boundary between two clips, preserves outer bounds and linked A/V sync, clamps to source limits, works during playback, and persists across Save/Open',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s82_roll_');
      addTearDown(() {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final container = await _createContainer(tmp);

      final proj = container.read(projectProvider.notifier);
      final playback = container.read(playbackProvider.notifier);
      await proj.createAndOpenProject(name: 'Roll Edit Test');

      // Two adjacent linked A/V clips + a third downstream clip that must remain untouched:
      // Pair 1 (v1/a1): [0..3s], sourceIn=0, maxSource=4.0s (can extend right by at most +1.0s)
      // Pair 2 (v2/a2): [3..6s], sourceIn=0.6s, maxSource=6.0s, speed=1.5x (can extend left by at most -(0.6s / 1.5) = -0.4s!)
      // Downstream v3:  [6..8s] (must NEVER move during Roll Edit of Pair 1 & Pair 2!)
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v1',
        trackId: 'v1',
        startUs: 0,
        durationUs: 3000000,
        sourceInUs: 0,
        maxSourceDurationUs: 4000000,
        linkedGroupId: 'roll-1',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 0,
        durationUs: 3000000,
        sourceInUs: 0,
        maxSourceDurationUs: 4000000,
        linkedGroupId: 'roll-1',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v2',
        trackId: 'v1',
        startUs: 3000000,
        durationUs: 3000000,
        sourceInUs: 600000,
        maxSourceDurationUs: 6000000,
        speed: 1.5,
        linkedGroupId: 'roll-2',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a2',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 3000000,
        durationUs: 3000000,
        sourceInUs: 600000,
        maxSourceDurationUs: 6000000,
        speed: 1.5,
        linkedGroupId: 'roll-2',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v3_untouched',
        trackId: 'v1',
        startUs: 6000000,
        durationUs: 2000000,
      )));

      // 1) Roll boundary at start of project (rightClipId: 'v1') or end of project (leftClipId: 'v3_untouched') is rejected
      expect(
        proj.rollEditClips(rightClipId: 'v1', timelineDeltaUs: 200000),
        isFalse,
      );
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      expect(
        proj.rollEditClips(
            leftClipId: 'v3_untouched', timelineDeltaUs: 200000),
        isFalse,
      );
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      // 2) Roll shared boundary between v1 and v2 right by +0.8s (3.0s -> 3.8s) during playback:
      playback.play();
      expect(
        proj.rollEditClips(leftClipId: 'v1', newBoundaryUs: 3800000),
        isTrue,
      );
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.timelineStartUs, 0);
      expect(cur.clipById('v1')!.durationUs, 3800000);
      expect(cur.clipById('a1')!.durationUs, 3800000);

      expect(cur.clipById('v2')!.timelineStartUs, 3800000);
      expect(cur.clipById('v2')!.durationUs, 2200000);
      // At speed=1.5x, +0.8s timeline roll increases sourceIn by 0.8s * 1.5 = +1.2s (0.6s -> 1.8s)
      expect(cur.clipById('v2')!.sourceInUs, 1800000);
      expect(cur.clipById('a2')!.timelineStartUs, 3800000);
      expect(cur.clipById('a2')!.durationUs, 2200000);
      expect(cur.clipById('a2')!.sourceInUs, 1800000);

      // Pair duration sum is preserved (3.8s + 2.2s = 6.0s) and v3 is untouched at 6.0s!
      expect(
        cur.clipById('v1')!.durationUs + cur.clipById('v2')!.durationUs,
        6000000,
      );
      expect(cur.clipById('v3_untouched')!.timelineStartUs, 6000000);

      // 3) Single Undo during playback restores boundary to 3.0s
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.durationUs, 3000000);
      expect(cur.clipById('v2')!.timelineStartUs, 3000000);
      expect(cur.clipById('v2')!.durationUs, 3000000);
      expect(cur.clipById('v2')!.sourceInUs, 600000);

      // 4) Roll left by -2.0s -> clamps to -0.4s (400,000 us) because v2 sourceIn=600,000 us at speed=1.5x!
      expect(
        proj.rollEditClips(rightClipId: 'v2', timelineDeltaUs: -2000000),
        isTrue,
      );
      playback.pause();

      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.durationUs, 2600000);
      expect(cur.clipById('a1')!.durationUs, 2600000);
      expect(cur.clipById('v2')!.timelineStartUs, 2600000);
      expect(cur.clipById('v2')!.durationUs, 3400000);
      expect(cur.clipById('v2')!.sourceInUs, 0);
      expect(cur.clipById('a2')!.sourceInUs, 0);
      expect(cur.clipById('v3_untouched')!.timelineStartUs, 6000000);

      // 5) Save project and reopen in a fresh container to verify zero data corruption
      final savePath = p.join(tmp.path, 'stage8_2_saved.vxproj');
      expect(await proj.saveProject(saveAsPath: savePath), isTrue);

      container.read(engineControllerProvider).dispose();
      container.read(sqliteCacheProvider).dispose();
      container.dispose();

      final container2 = await _createContainer(tmp);
      addTearDown(() {
        final c = container2.read(sqliteCacheProvider);
        final e = container2.read(engineControllerProvider);
        container2.dispose();
        e.dispose();
        c.dispose();
      });

      await container2.read(projectProvider.notifier).openProject(savePath);
      final loaded = container2.read(projectProvider).project;
      expect(loaded.clipById('v1')!.durationUs, 2600000);
      expect(loaded.clipById('v2')!.timelineStartUs, 2600000);
      expect(loaded.clipById('v2')!.durationUs, 3400000);
      expect(loaded.clipById('v2')!.sourceInUs, 0);
      expect(loaded.clipById('v3_untouched')!.timelineStartUs, 6000000);
    });
  });
}
