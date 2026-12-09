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
import 'package:vexumi/state/settings_provider.dart';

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

TimelineClip _makeClip({
  required String id,
  required String trackId,
  required int startUs,
  required int durationUs,
  ClipKind kind = ClipKind.video,
  String? assetId = 'asset-1',
  int sourceInUs = 0,
  int maxSourceDurationUs = 20000000,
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
    linkedGroupId: linkedGroupId,
  );
}

void main() {
  group('Stage 8.1 — Ripple Delete', () {
    test(
        'normal Delete keeps gap; Ripple Delete of single clip closes gap and undoes in 1 Ctrl+Z',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s81_rd1_');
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
      await proj.createAndOpenProject(name: 'Ripple Delete Single');

      final c1 = _makeClip(id: 'c1', trackId: 'v1', startUs: 0, durationUs: 2000000);
      final c2 = _makeClip(
          id: 'c2', trackId: 'v1', startUs: 2000000, durationUs: 3000000);
      final c3 = _makeClip(
          id: 'c3', trackId: 'v1', startUs: 5000000, durationUs: 4000000);
      proj.applyEditorCommand(AddClipCommand(c1));
      proj.applyEditorCommand(AddClipCommand(c2));
      proj.applyEditorCommand(AddClipCommand(c3));

      // 1) Normal Delete leaves c3 at 5.0s
      playback.selectClip('c2');
      proj.deleteSelectedClips();
      expect(
        container.read(projectProvider).project.clipById('c3')!.timelineStartUs,
        5000000,
      );
      proj.undo();
      expect(container.read(projectProvider).project.clips.length, 3);

      // 2) Ripple Delete removes c2 (3.0s) and shifts c3 from 5.0s -> 2.0s
      playback.selectClip('c2');
      proj.rippleDeleteSelectedClips();
      final afterClips = container.read(projectProvider).project.clips;
      expect(afterClips.map((c) => c.id).toList(), ['c1', 'c3']);
      expect(afterClips.firstWhere((c) => c.id == 'c1').timelineStartUs, 0);
      expect(
          afterClips.firstWhere((c) => c.id == 'c3').timelineStartUs, 2000000);

      // 3) Single Ctrl+Z restores c2 and puts c3 back at 5.0s
      proj.undo();
      final restored = container.read(projectProvider).project;
      expect(restored.clips.length, 3);
      expect(restored.clipById('c2')!.timelineStartUs, 2000000);
      expect(restored.clipById('c3')!.timelineStartUs, 5000000);

      // 4) Redo re-applies Ripple Delete
      proj.redo();
      expect(
        container.read(projectProvider).project.clipById('c3')!.timelineStartUs,
        2000000,
      );
    });

    test(
        'Ripple Delete of multiple overlapping and disjoint clips across tracks uses interval union (no double shift) and respects locked tracks',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s81_rd_multi_');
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
      await proj.createAndOpenProject(name: 'Ripple Delete Multi');

      // Track v1: [0..2s], [2..5s] (selected), [6..8s]
      // Track v2: [3..6s] (selected, overlaps [2..5s] -> union is [2..6s] = 4s!), [6..9s]
      // Track t1 (locked): [2..5s] (selected, must NOT be deleted) and [6..8s] (must NOT shift)
      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 'v1_a', trackId: 'v1', startUs: 0, durationUs: 2000000)));
      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 'v1_del', trackId: 'v1', startUs: 2000000, durationUs: 3000000)));
      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 'v1_after', trackId: 'v1', startUs: 6000000, durationUs: 2000000)));

      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 'v2_del', trackId: 'v2', startUs: 3000000, durationUs: 3000000)));
      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 'v2_after', trackId: 'v2', startUs: 6000000, durationUs: 3000000)));

      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 't1_locked_sel', trackId: 't1', startUs: 2000000, durationUs: 3000000, kind: ClipKind.text)));
      proj.applyEditorCommand(
          AddClipCommand(_makeClip(id: 't1_locked_after', trackId: 't1', startUs: 6000000, durationUs: 2000000, kind: ClipKind.text)));

      // Lock track t1
      proj.toggleTrackLock('t1');

      playback.selectAllClips(['v1_del', 'v2_del', 't1_locked_sel']);
      proj.rippleDeleteSelectedClips();

      final pAfter = container.read(projectProvider).project;
      // Union of [2..5s] and [3..6s] is [2..6s] (4s total, NOT 3s+3s=6s).
      expect(pAfter.clipById('v1_del'), isNull);
      expect(pAfter.clipById('v2_del'), isNull);
      expect(pAfter.clipById('v1_after')!.timelineStartUs, 2000000);
      expect(pAfter.clipById('v2_after')!.timelineStartUs, 2000000);

      // Locked track clips must remain untouched
      expect(pAfter.clipById('t1_locked_sel')!.timelineStartUs, 2000000);
      expect(pAfter.clipById('t1_locked_after')!.timelineStartUs, 6000000);

      // Undo in one step
      proj.undo();
      final pUndone = container.read(projectProvider).project;
      expect(pUndone.clipById('v1_del')!.timelineStartUs, 2000000);
      expect(pUndone.clipById('v2_del')!.timelineStartUs, 3000000);
      expect(pUndone.clipById('v1_after')!.timelineStartUs, 6000000);
      expect(pUndone.clipById('v2_after')!.timelineStartUs, 6000000);
    });
  });

  group('Stage 8.1 — Ripple Trim & Linked Audio/Video Sync', () {
    test(
        'Ripple Trim tail and head with linked audio/video, source limits clamping, preview consistency, and 1-step Undo',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s81_rt_');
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
      await proj.createAndOpenProject(name: 'Ripple Trim Linked');

      // Linked A/V pair 1 at [0..4s] (maxSource = 6s, sourceIn = 1s -> max extendable tail = 5s)
      final v1 = _makeClip(
        id: 'v_1',
        trackId: 'v1',
        startUs: 0,
        durationUs: 4000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 6000000,
      );
      final a1 = _makeClip(
        id: 'a_1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 0,
        durationUs: 4000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 6000000,
      );
      // Linked A/V pair 2 at [4..7s]
      final v2 = _makeClip(
        id: 'v_2',
        trackId: 'v1',
        startUs: 4000000,
        durationUs: 3000000,
        linkedGroupId: 'grp-2',
      );
      final a2 = _makeClip(
        id: 'a_2',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 4000000,
        durationUs: 3000000,
        linkedGroupId: 'grp-2',
      );

      proj.applyEditorCommand(AddClipCommand(v1));
      proj.applyEditorCommand(AddClipCommand(a1));
      proj.applyEditorCommand(AddClipCommand(v2));
      proj.applyEditorCommand(AddClipCommand(a2));

      // 1) Tail Ripple Trim: request extending v_1 to 9s, must clamp to max source (5s)
      //    and push both v_2 and a_2 from 4s -> 5s (+1s).
      final previewTail = proj.previewRippleTrim(
        'v_1',
        newStartUs: 0,
        newDurationUs: 9000000,
        newSourceInUs: 1000000,
        isHeadTrim: false,
      );
      expect(previewTail['v_1']!.durationUs, 5000000);
      expect(previewTail['a_1']!.durationUs, 5000000);
      expect(previewTail['v_2']!.startUs, 5000000);
      expect(previewTail['a_2']!.startUs, 5000000);

      proj.rippleTrimClip(
        'v_1',
        newStartUs: 0,
        newDurationUs: 9000000,
        newSourceInUs: 1000000,
        isHeadTrim: false,
      );
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('v_1')!.durationUs, 5000000);
      expect(cur.clipById('a_1')!.durationUs, 5000000);
      expect(cur.clipById('v_2')!.timelineStartUs, 5000000);
      expect(cur.clipById('a_2')!.timelineStartUs, 5000000);

      // 2) Head Ripple Trim on v_1: trim 2s off the start (duration 5s -> 3s, sourceIn 1s -> 3s).
      //    v_1 and a_1 stay anchored at startUs=0 with duration=3s, while v_2 and a_2 shift 5s -> 3s!
      proj.rippleTrimClip(
        'v_1',
        newStartUs: 2000000,
        newDurationUs: 3000000,
        newSourceInUs: 3000000,
        isHeadTrim: true,
      );
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v_1')!.timelineStartUs, 0);
      expect(cur.clipById('v_1')!.durationUs, 3000000);
      expect(cur.clipById('v_1')!.sourceInUs, 3000000);
      expect(cur.clipById('a_1')!.timelineStartUs, 0);
      expect(cur.clipById('a_1')!.durationUs, 3000000);
      expect(cur.clipById('a_1')!.sourceInUs, 3000000);
      expect(cur.clipById('v_2')!.timelineStartUs, 3000000);
      expect(cur.clipById('a_2')!.timelineStartUs, 3000000);

      // 3) Single Undo reverts Head Ripple Trim
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v_1')!.durationUs, 5000000);
      expect(cur.clipById('v_1')!.sourceInUs, 1000000);
      expect(cur.clipById('v_2')!.timelineStartUs, 5000000);
      expect(cur.clipById('a_2')!.timelineStartUs, 5000000);

      // 4) Second Undo reverts Tail Ripple Trim
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v_1')!.durationUs, 4000000);
      expect(cur.clipById('v_2')!.timelineStartUs, 4000000);
      expect(cur.clipById('a_2')!.timelineStartUs, 4000000);
    });
  });

  group('Stage 8.1 — Zoom-Aware Magnetic Snapping, Priorities & Persistence', () {
    test(
        'pixel distance scales with zoom, excludes self, prioritizes playhead > marker > selectedClipEdge > clipEdge, and persists snap toggle',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s81_snap_');
      addTearDown(() {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final container = await _createContainer(tmp);
      final proj = container.read(projectProvider.notifier);
      final playback = container.read(playbackProvider.notifier);
      final settings = container.read(settingsProvider.notifier);
      await proj.createAndOpenProject(name: 'Snapping Verification');

      // Place clipA at [0..2.000s] and clipB at [5.000s..7.000s]
      final clipA = _makeClip(
          id: 'clipA', trackId: 'v1', startUs: 0, durationUs: 2000000);
      final clipB = _makeClip(
          id: 'clipB', trackId: 'v1', startUs: 5000000, durationUs: 2000000);
      proj.applyEditorCommand(AddClipCommand(clipA));
      proj.applyEditorCommand(AddClipCommand(clipB));

      // 1) Zoom dependence: candidate at 2.150s (150ms from clipA end 2.000s).
      //    At high zoom (200 px/s), 10px = 50ms -> 150ms is OUTSIDE snap radius.
      //    At low zoom (40 px/s), 10px = 250ms -> 150ms is INSIDE snap radius!
      final highZoomEval = proj.evaluateSnap(
        2150000,
        excludeClipId: 'clipB',
        zoomPxPerSec: 200.0,
      );
      expect(highZoomEval.didSnap, isFalse);

      final lowZoomEval = proj.evaluateSnap(
        2150000,
        excludeClipId: 'clipB',
        zoomPxPerSec: 40.0,
      );
      expect(lowZoomEval.didSnap, isTrue);
      expect(lowZoomEval.snappedUs, 2000000);
      expect(lowZoomEval.snapLineUs, 2000000);

      // 2) Self-exclusion: clipA at 2.000s must never snap to its own 2.000s end
      final selfEval = proj.evaluateSnap(
        2010000,
        excludeClipId: 'clipA',
        zoomPxPerSec: 100.0,
      );
      expect(selfEval.didSnap, isFalse);

      // 3) Trailing-edge snapping: dragging a 1.0s clip to 3.95s snaps its
      //    trailing edge (4.95s) to clipB's start (5.00s) -> snappedStart = 4.00s!
      final trailEval = proj.evaluateSnap(
        3950000,
        candidateDurationUs: 1000000,
        excludeClipId: 'clipA',
        zoomPxPerSec: 100.0,
      );
      expect(trailEval.didSnap, isTrue);
      expect(trailEval.snappedUs, 4000000);
      expect(trailEval.snapLineUs, 5000000);

      // 4) Competing targets priority within tie window:
      //    At zoom=100 px/s (10px = 100ms, tie window 2.5px = 25ms):
      //    - unselected clipA end is at 2,000,000 us
      //    - marker is at 2,010,000 us
      //    - playhead is at 2,015,000 us
      //    Candidate at 2,005,000 us is within tieWindow of all three:
      //    playhead (priority 0) must beat marker (1) and clipEdge (3)!
      proj.addMarker(positionUs: 2010000, label: 'Beat');
      playback.seekUs(2015000);
      final prioPlayhead = proj.evaluateSnap(
        2005000,
        zoomPxPerSec: 100.0,
      );
      expect(prioPlayhead.didSnap, isTrue);
      expect(prioPlayhead.targetKind, SnapTargetKind.playhead);
      expect(prioPlayhead.snappedUs, 2015000);

      // Move playhead far away: marker (priority 1) must beat clipEdge (3)!
      playback.seekUs(9000000);
      final prioMarker = proj.evaluateSnap(
        2005000,
        zoomPxPerSec: 100.0,
      );
      expect(prioMarker.didSnap, isTrue);
      expect(prioMarker.targetKind, SnapTargetKind.marker);

      // 5) Toggle snap off & verify persistence in SQLite cache across container restart
      settings.toggleSnap();
      expect(container.read(settingsProvider).snapEnabled, isFalse);
      final disabledEval = proj.evaluateSnap(2005000, zoomPxPerSec: 100.0);
      expect(disabledEval.didSnap, isFalse);

      // Save project with linked clips & marker, reopen in fresh container
      proj.linkClips({'clipA', 'clipB'});
      final savedPath = p.join(tmp.path, 'ripple_snap_saved.vxproj');
      expect(await proj.saveProject(saveAsPath: savedPath), isTrue);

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

      // Persisted snapEnabled == false is reloaded from SQLite
      expect(container2.read(settingsProvider).snapEnabled, isFalse);

      await container2.read(projectProvider.notifier).openProject(savedPath);
      final loadedProj = container2.read(projectProvider).project;
      expect(loadedProj.markers.length, 1);
      expect(
        loadedProj.clipById('clipA')!.linkedGroupId,
        equals(loadedProj.clipById('clipB')!.linkedGroupId),
      );
      expect(loadedProj.clipById('clipA')!.linkedGroupId, isNotNull);
    });
  });
}
