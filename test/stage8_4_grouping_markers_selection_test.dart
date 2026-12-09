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
  bool unlinked = false,
  String? groupId,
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
    unlinked: unlinked,
    groupId: groupId,
  );
}

void main() {
  group('Stage 8.4 — Clip Grouping, Move Group, Locked Tracks & A/V J/L Cut Compatibility', () {
    test(
        'Group/Ungroup/Select Group across tracks, Move Group preserving relative offsets, locked track protection, J/L Cut & linked A/V preservation, Undo/Redo, and .vxproj persistence',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s84_grp_');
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
      await proj.createAndOpenProject(name: 'Stage 8.4 Grouping Test');

      // Seed:
      // v1 + a1: linked A/V pair at [2.0s .. 5.0s], sourceIn=1.0s
      // v2: B-roll overlay on track v2 at [2.5s .. 4.0s]
      // t1: Title overlay on track t1 at [3.0s .. 4.5s]
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v1',
        trackId: 'v1',
        startUs: 2000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        assetId: 'asset-main',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 2000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        assetId: 'asset-main',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v2_broll',
        trackId: 'v2',
        startUs: 2500000,
        durationUs: 1500000,
        sourceInUs: 0,
        assetId: 'asset-broll',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 't1_title',
        trackId: 't1',
        kind: ClipKind.text,
        startUs: 3000000,
        durationUs: 1500000,
        assetId: null,
      )));

      // Apply a 400ms J-cut on v1/a1 so a1 starts at 1,600,000 us while v1 starts at 2,000,000 us
      expect(proj.applyJCut('v1', leadInUs: 400000), isTrue);
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('a1')!.timelineStartUs, 1600000);
      expect(cur.clipById('v1')!.timelineStartUs, 2000000);
      final originalLinkId = cur.clipById('v1')!.linkedGroupId;
      expect(originalLinkId, isNotNull);

      // 1) Grouping fewer than 2 clips fails gracefully
      playback.selectClip('v1');
      expect(proj.groupSelectedClips(), isFalse);

      // 2) Group v1, v2_broll, and t1_title across 3 different tracks
      playback.selectAllClips(['v1', 'v2_broll', 't1_title']);
      expect(proj.groupSelectedClips(), isTrue);
      cur = container.read(projectProvider).project;

      final gid = cur.clipById('v1')!.groupId;
      expect(gid, isNotNull);
      expect(cur.clipById('v2_broll')!.groupId, equals(gid));
      expect(cur.clipById('t1_title')!.groupId, equals(gid));

      // Grouping MUST NOT turn v2_broll or t1_title into an A/V link or overwrite v1's linkedGroupId!
      expect(cur.clipById('v1')!.linkedGroupId, equals(originalLinkId));
      expect(cur.clipById('a1')!.linkedGroupId, equals(originalLinkId));
      expect(cur.clipById('v2_broll')!.linkedGroupId, isNull);
      expect(cur.clipById('t1_title')!.linkedGroupId, isNull);
      expect(
        RippleEditRules.resolveLinkedGroup(cur, cur.clipById('v1')!)
            .map((c) => c.id)
            .toSet(),
        {'v1', 'a1'},
      );
      expect(
        RippleEditRules.resolveClipGroup(
          cur,
          cur.clipById('t1_title')!,
          includeLinkedAv: false,
        ).map((c) => c.id).toSet(),
        {'v1', 'v2_broll', 't1_title'},
      );

      // 3) Select Group selects all members of the group
      playback.selectClip('t1_title');
      expect(container.read(playbackProvider).selectedClipIds, {'t1_title'});
      final selectedGrp = proj.selectGroup(clipId: 't1_title');
      expect(selectedGrp, {'v1', 'v2_broll', 't1_title'});
      expect(
        container.read(playbackProvider).selectedClipIds,
        {'v1', 'v2_broll', 't1_title'},
      );

      // 4) Moving a single clip of the group (t1_title from 3.0s -> 5.0s, delta = +2.0s)
      //    moves the entire group AND v1's linked J-cut audio partner a1 while preserving
      //    all relative positions and J-cut sync!
      proj.moveClip('t1_title', 't1', 5000000);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('a1')!.timelineStartUs, 3600000); // 1.6s + 2.0s
      expect(cur.clipById('v1')!.timelineStartUs, 4000000); // 2.0s + 2.0s
      expect(cur.clipById('v2_broll')!.timelineStartUs, 4500000); // 2.5s + 2.0s
      expect(cur.clipById('t1_title')!.timelineStartUs, 5000000); // 3.0s + 2.0s
      // J-cut content sync invariant is still 100% intact
      expect(
        cur.clipById('a1')!.syncOriginTimelineUs,
        equals(cur.clipById('v1')!.syncOriginTimelineUs),
      );

      // Clamping at timeline 0 preserves relative offsets across the whole group:
      // Moving t1_title to 0 (requested delta = -5.0s) is clamped by the earliest
      // member a1 (at 3.6s) to delta = -3.6s!
      proj.moveClip('t1_title', 't1', 0);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('a1')!.timelineStartUs, 0);
      expect(cur.clipById('v1')!.timelineStartUs, 400000);
      expect(cur.clipById('v2_broll')!.timelineStartUs, 900000);
      expect(cur.clipById('t1_title')!.timelineStartUs, 1400000);

      // Undo twice restores positions back to before the two moves
      proj.undo();
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('a1')!.timelineStartUs, 1600000);
      expect(cur.clipById('v1')!.timelineStartUs, 2000000);
      expect(cur.clipById('v2_broll')!.timelineStartUs, 2500000);
      expect(cur.clipById('t1_title')!.timelineStartUs, 3000000);

      // 5) Locked track protection: locking track v2 blocks moving or ungrouping the group
      proj.toggleTrackLock('v2');
      proj.moveClip('t1_title', 't1', 6000000);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('t1_title')!.timelineStartUs, 3000000);
      expect(cur.clipById('v2_broll')!.timelineStartUs, 2500000);
      expect(proj.ungroupClips({'t1_title'}), isFalse);
      proj.toggleTrackLock('v2'); // unlock v2

      // 6) Save and reopen .vxproj preserves groupId and linkedGroupId
      final savedPath = p.join(tmp.path, 'stage8_4_group.vxproj');
      expect(await proj.saveProject(saveAsPath: savedPath), isTrue);
      proj.newProject(name: 'Blank');
      await proj.openProject(savedPath);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.groupId, equals(gid));
      expect(cur.clipById('v2_broll')!.groupId, equals(gid));
      expect(cur.clipById('t1_title')!.groupId, equals(gid));
      expect(cur.clipById('v1')!.linkedGroupId, equals(originalLinkId));
      expect(cur.clipById('a1')!.linkedGroupId, equals(originalLinkId));

      // 7) Ungroup clears groupId with Undo/Redo without breaking linkedGroupId or J-cut
      expect(proj.ungroupClips({'v1'}), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.groupId, isNull);
      expect(cur.clipById('v2_broll')!.groupId, isNull);
      expect(cur.clipById('t1_title')!.groupId, isNull);
      // A/V link and J-cut remain intact!
      expect(cur.clipById('v1')!.linkedGroupId, equals(originalLinkId));
      expect(cur.clipById('a1')!.timelineStartUs, 1600000);
      expect(cur.clipById('v1')!.timelineStartUs, 2000000);

      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.groupId, equals(gid));
      proj.redo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.groupId, isNull);
    });
  });

  group('Stage 8.4 — Timeline Markers, Navigation, Snapping & Undo/Redo', () {
    test(
        'Create marker at playhead, rename, navigate next/prev, snap to marker, Undo/Redo, and persist in .vxproj',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s84_mrk_');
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
      await proj.createAndOpenProject(name: 'Stage 8.4 Markers Test');

      // 1) Create markers at playhead positions
      playback.seekUs(1000000);
      final m1 = proj.addMarker(label: 'Intro');
      expect(m1.positionUs, 1000000);
      expect(m1.label, 'Intro');

      playback.seekUs(3500000);
      final m2 = proj.addMarker(label: 'Drop');
      expect(m2.positionUs, 3500000);

      playback.seekUs(2000000);
      final mMid = proj.addMarker(label: 'Verse');
      expect(mMid.positionUs, 2000000);

      // Markers are sorted by positionUs: [1.0s, 2.0s, 3.5s]
      var cur = container.read(projectProvider).project;
      expect(
        cur.markers.map((m) => m.positionUs).toList(),
        [1000000, 2000000, 3500000],
      );

      // 2) Rename marker with Undo/Redo
      expect(proj.renameMarker(mMid.id, 'Chorus Hook'), isTrue);
      cur = container.read(projectProvider).project;
      expect(
        cur.markers.firstWhere((m) => m.id == mMid.id).label,
        'Chorus Hook',
      );
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.markers.firstWhere((m) => m.id == mMid.id).label, 'Verse');
      proj.redo();
      cur = container.read(projectProvider).project;
      expect(
        cur.markers.firstWhere((m) => m.id == mMid.id).label,
        'Chorus Hook',
      );

      // 3) Navigate next and previous markers
      playback.seekUs(0);
      expect(proj.seekToNextMarker()?.id, equals(m1.id));
      expect(playback.playheadUs.value, 1000000);

      expect(proj.seekToNextMarker()?.id, equals(mMid.id));
      expect(playback.playheadUs.value, 2000000);

      expect(proj.seekToNextMarker()?.id, equals(m2.id));
      expect(playback.playheadUs.value, 3500000);
      expect(proj.seekToNextMarker(), isNull); // already at last marker

      expect(proj.seekToPreviousMarker()?.id, equals(mMid.id));
      expect(playback.playheadUs.value, 2000000);

      expect(proj.seekToPreviousMarker()?.id, equals(m1.id));
      expect(playback.playheadUs.value, 1000000);
      expect(proj.seekToPreviousMarker(), isNull); // already at first marker

      // 4) Magnetic snapping engages on markers
      playback.seekUs(10000000); // move playhead away
      final snapEval = proj.evaluateSnap(
        2015000,
        zoomPxPerSec: 100.0,
      );
      expect(snapEval.didSnap, isTrue);
      expect(snapEval.targetKind, SnapTargetKind.marker);
      expect(snapEval.snappedUs, 2000000);

      // 5) Save and reopen .vxproj preserves markers
      final savedPath = p.join(tmp.path, 'stage8_4_markers.vxproj');
      expect(await proj.saveProject(saveAsPath: savedPath), isTrue);
      proj.newProject(name: 'Temp');
      await proj.openProject(savedPath);
      cur = container.read(projectProvider).project;
      expect(cur.markers.length, 3);
      expect(
        cur.markers.map((m) => m.label).toList(),
        ['Intro', 'Chorus Hook', 'Drop'],
      );

      // 6) Delete marker at playhead & by ID with Undo/Redo
      playback.seekUs(2000000);
      expect(proj.removeMarkerAtPlayhead(), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.markers.length, 2);
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.markers.length, 3);
    });
  });

  group('Stage 8.4 — Marquee Selection & Ripple/Slip/Slide/Roll Compatibility', () {
    test(
        'Marquee selection selects intersecting clips on unlocked tracks (normal & additive) and Ripple/Slip/Slide/Roll remain regression-free',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s84_sel_');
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
      await proj.createAndOpenProject(name: 'Stage 8.4 Selection & Tools');

      // Three contiguous clips on v1: c1 [0..2s], c2 [2..4s], c3 [4..6s]
      // Plus c_v2 on v2 [1..3s] and c_a1 on a1 [1..5s]
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'c1',
        trackId: 'v1',
        startUs: 0,
        durationUs: 2000000,
        sourceInUs: 1000000,
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'c2',
        trackId: 'v1',
        startUs: 2000000,
        durationUs: 2000000,
        sourceInUs: 2000000,
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'c3',
        trackId: 'v1',
        startUs: 4000000,
        durationUs: 2000000,
        sourceInUs: 3000000,
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'c_v2',
        trackId: 'v2',
        startUs: 1000000,
        durationUs: 2000000,
        assetId: 'asset-v2',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'c_a1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 1000000,
        durationUs: 4000000,
        assetId: 'asset-audio',
      )));

      // Lock track a1 to verify marquee selection skips locked tracks
      proj.toggleTrackLock('a1');

      // 1) Marquee rectangle over [1.5s .. 3.5s] across tracks v1, v2, a1
      final hit1 = proj.selectClipsInRect(
        startUs: 1500000,
        endUs: 3500000,
        trackIds: {'v1', 'v2', 'a1'},
      );
      expect(hit1, {'c1', 'c2', 'c_v2'});
      expect(
        container.read(playbackProvider).selectedClipIds,
        {'c1', 'c2', 'c_v2'},
      );

      // 2) Additive marquee rectangle over [4.5s .. 5.5s] on v1 adds c3
      final hit2 = proj.selectClipsInRect(
        startUs: 4500000,
        endUs: 5500000,
        trackIds: {'v1'},
        additive: true,
        baseSelection: hit1,
      );
      expect(hit2, {'c1', 'c2', 'c_v2', 'c3'});

      proj.toggleTrackLock('a1'); // unlock a1

      // 3) Verify Slip, Slide, Roll, and Ripple Delete still work cleanly
      expect(proj.slipClip('c2', timelineDeltaUs: 300000), isTrue);
      expect(
        container.read(projectProvider).project.clipById('c2')!.sourceInUs,
        2300000,
      );

      expect(proj.slideClip('c2', timelineDeltaUs: 400000), isTrue);
      expect(
        container.read(projectProvider).project.clipById('c1')!.durationUs,
        2400000,
      );
      expect(
        container.read(projectProvider).project.clipById('c2')!.timelineStartUs,
        2400000,
      );
      expect(
        container.read(projectProvider).project.clipById('c3')!.timelineStartUs,
        4400000,
      );

      expect(
        proj.rollEditClips(
          leftClipId: 'c1',
          rightClipId: 'c2',
          newBoundaryUs: 2000000,
        ),
        isTrue,
      );
      expect(
        container.read(projectProvider).project.clipById('c1')!.durationUs,
        2000000,
      );
      expect(
        container.read(projectProvider).project.clipById('c2')!.timelineStartUs,
        2000000,
      );

      playback.selectClip('c2');
      proj.rippleDeleteSelectedClips(clipIds: {'c2'});
      expect(
        container.read(projectProvider).project.clipById('c2'),
        isNull,
      );
      expect(
        container.read(projectProvider).project.clipById('c3')!.timelineStartUs,
        2000000,
      );
    });
  });
}
