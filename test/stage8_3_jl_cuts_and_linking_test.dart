import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/export_provider.dart';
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
  );
}

void main() {
  group('Stage 8.3 — J-Cut, L-Cut & Implicit/Explicit A/V Sync Invariants', () {
    test(
        'J-cut and L-cut preserve source content sync, keep microsecond audio precision vs frame-accurate video, roll contiguous same-track neighbor without overlap, and preserve implicit/explicit links',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s83_jl_');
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
      await proj.createAndOpenProject(name: 'J/L Cut Precision Test');

      // Two contiguous implicitly-linked A/V pairs (no initial linkedGroupId!):
      // Clip 1 (v1/a1): [0..3s], sourceIn=0, maxSource=6s, asset='asset-A'
      // Clip 2 (v2/a2): [3..6s], sourceIn=1s, maxSource=8s, asset='asset-B'
      // Plus an unrelated cut from 'asset-B' at [10..12s] that must NEVER be grouped with Clip 2!
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v1',
        trackId: 'v1',
        startUs: 0,
        durationUs: 3000000,
        sourceInUs: 0,
        maxSourceDurationUs: 6000000,
        assetId: 'asset-A',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 0,
        durationUs: 3000000,
        sourceInUs: 0,
        maxSourceDurationUs: 6000000,
        assetId: 'asset-A',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v2',
        trackId: 'v1',
        startUs: 3000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 8000000,
        assetId: 'asset-B',
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a2',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 3000000,
        durationUs: 3000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 8000000,
        assetId: 'asset-B',
      )));

      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a_unrelated',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 10000000,
        durationUs: 2000000,
        sourceInUs: 1000000,
        maxSourceDurationUs: 8000000,
        assetId: 'asset-B',
      )));

      // 1) J-Cut on Clip 2 with sub-frame microsecond audio precision (450,123 us):
      //    a2 starts 450,123 us earlier (at 2,549,877 us) with duration 3,450,123 us
      //    and sourceIn = 1,000,000 - 450,123 = 549,877 us!
      //    v2 stays at [3,000,000 .. 6,000,000 us] with sourceIn = 1,000,000 us.
      //    a1 (contiguous on track a1) shortens its tail to 2,549,877 us (zero overlap!).
      expect(proj.applyJCut('v2', leadInUs: 450123), isTrue);
      var cur = container.read(projectProvider).project;
      final v2AfterJ = cur.clipById('v2')!;
      final a2AfterJ = cur.clipById('a2')!;
      final a1AfterJ = cur.clipById('a1')!;

      expect(v2AfterJ.timelineStartUs, 3000000);
      expect(v2AfterJ.durationUs, 3000000);
      expect(v2AfterJ.sourceInUs, 1000000);

      // Audio kept exact microsecond timing (no artificial rounding to 30fps frame boundary!)
      expect(a2AfterJ.timelineStartUs, 3000000 - 450123);
      expect(a2AfterJ.durationUs, 3000000 + 450123);
      expect(a2AfterJ.sourceInUs, 1000000 - 450123);
      // Content sync invariant: syncOriginTimelineUs of v2 and a2 are identical (2,000,000 us)!
      expect(a2AfterJ.syncOriginTimelineUs, equals(v2AfterJ.syncOriginTimelineUs));
      // Contiguous preceding audio clip was rolled back with zero overlap
      expect(a1AfterJ.timelineEndUs, equals(a2AfterJ.timelineStartUs));

      // Verify resolveLinkedGroup STILL links v2 and a2 despite different start/duration/sourceIn,
      // and never includes a_unrelated!
      final linked2 = RippleEditRules.resolveLinkedGroup(cur, v2AfterJ);
      expect(linked2.map((c) => c.id).toSet(), {'v2', 'a2'});

      // Single Undo reverts the J-cut
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('a2')!.timelineStartUs, 3000000);
      expect(cur.clipById('a1')!.durationUs, 3000000);

      // 2) L-Cut on Clip 1 by +600,000 us:
      //    a1 extends its tail from 3.0s -> 3.6s; contiguous a2 trims its head from 3.0s -> 3.6s
      //    (and advances a2.sourceInUs from 1.0s -> 1.6s to stay in sync with v2!).
      expect(proj.applyLCut('v1', tailOutUs: 600000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.durationUs, 3000000);
      expect(cur.clipById('a1')!.durationUs, 3600000);
      expect(cur.clipById('a2')!.timelineStartUs, 3600000);
      expect(cur.clipById('a2')!.durationUs, 2400000);
      expect(cur.clipById('a2')!.sourceInUs, 1600000);
      expect(
        cur.clipById('a2')!.syncOriginTimelineUs,
        equals(cur.clipById('v2')!.syncOriginTimelineUs),
      );

      // 3) Independent video head trim is frame-accurate (snaps 123,456 us to 30fps frame 133,333 us)
      expect(
        proj.independentTrimClip(
          'v1',
          newStartUs: 123456,
          newDurationUs: 3000000 - 123456,
          isHeadTrim: true,
        ),
        isTrue,
      );
      cur = container.read(projectProvider).project;
      expect(
        cur.clipById('v1')!.timelineStartUs,
        cur.fps.snapToFrameUs(123456),
      );
      expect(
        cur.clipById('v1')!.syncOriginTimelineUs,
        equals(cur.clipById('a1')!.syncOriginTimelineUs),
      );

      // Align A/V boundaries restores identical boundaries on Clip 1 when explicitly requested
      expect(proj.alignLinkedAvBoundaries('v1'), isTrue);
      cur = container.read(projectProvider).project;
      expect(
        cur.clipById('a1')!.timelineStartUs,
        equals(cur.clipById('v1')!.timelineStartUs),
      );
      expect(
        cur.clipById('a1')!.durationUs,
        equals(cur.clipById('v1')!.durationUs),
      );
    });
  });

  group('Stage 8.3 — Link / Unlink / Select Linked & Safety Guards', () {
    test(
        'Link, Unlink, and Select Linked work with Undo/Redo, protect locked tracks, and reject linking same-track or non-overlapping clips',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s83_link_');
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
      await proj.createAndOpenProject(name: 'Link Unlink Test');

      // Implicitly linked A/V pair at [0..3s] + second video clip on v1 at [5..8s]
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v1',
        trackId: 'v1',
        startUs: 0,
        durationUs: 3000000,
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'a1',
        trackId: 'a1',
        kind: ClipKind.audio,
        startUs: 0,
        durationUs: 3000000,
      )));
      proj.applyEditorCommand(AddClipCommand(_clip(
        id: 'v_far',
        trackId: 'v1',
        startUs: 5000000,
        durationUs: 3000000,
        assetId: 'asset-2',
      )));

      // 1) Select Linked Clips from 'v1' selects both 'v1' and 'a1'
      final selected = proj.selectLinkedClips(clipId: 'v1');
      expect(selected, {'v1', 'a1'});
      expect(container.read(playbackProvider).selectedClipIds, {'v1', 'a1'});

      // 2) Unlink Selected Clips marks both unlinked=true so resolveLinkedGroup no longer pairs them
      expect(proj.unlinkSelectedClips(), isTrue);
      var cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.unlinked, isTrue);
      expect(cur.clipById('a1')!.unlinked, isTrue);
      expect(
        RippleEditRules.resolveLinkedGroup(cur, cur.clipById('v1')!).length,
        1,
      );

      // Undo restores implicit link
      proj.undo();
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.unlinked, isFalse);
      expect(
        RippleEditRules.resolveLinkedGroup(cur, cur.clipById('v1')!).length,
        2,
      );
      proj.redo();

      // 3) Reject linking two clips on the same track ('v1' and 'v_far')
      playback.selectAllClips(['v1', 'v_far']);
      expect(proj.linkSelectedClips(), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      // 4) Reject linking non-overlapping clips on different tracks ('a1' [0..3s] and 'v_far' [5..8s])
      playback.selectAllClips(['a1', 'v_far']);
      expect(proj.linkSelectedClips(enforceOverlap: true), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
      proj.clearErrorBanner();

      // 5) Re-linking overlapping 'v1' and 'a1' succeeds and assigns shared linkedGroupId
      playback.selectAllClips(['v1', 'a1']);
      expect(proj.linkSelectedClips(), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v1')!.unlinked, isFalse);
      expect(cur.clipById('v1')!.linkedGroupId, isNotNull);
      expect(
        cur.clipById('v1')!.linkedGroupId,
        equals(cur.clipById('a1')!.linkedGroupId),
      );

      // 6) Locked track blocks unlinking
      proj.toggleTrackLock('a1');
      expect(proj.unlinkSelectedClips(), isFalse);
      expect(container.read(projectProvider).errorBanner, isNotNull);
    });
  });

  group('Stage 8.3 — Compatibility of Ripple, Slip, Slide, Roll & Native Export after J/L Cut', () {
    test(
        'Ripple, Slip, Slide, and Roll preserve J/L cut offsets without destroying them, and native playback/export succeed with different A/V boundaries',
        () async {
      final tmp = await Directory.systemTemp.createTemp('vexumi_s83_compat_');
      addTearDown(() {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final container = await _createContainer(tmp);

      final proj = container.read(projectProvider.notifier);
      final engine = container.read(engineControllerProvider);
      await proj.createAndOpenProject(name: 'J/L Compatibility & Export');

      // Three contiguous linked A/V pairs:
      // Pair 1 (v1/a1): [0..2s], sourceIn=1s, maxSource=8s
      // Pair 2 (v2/a2): [2..5s], sourceIn=2s, maxSource=10s
      // Pair 3 (v3/a3): [5..8s], sourceIn=1s, maxSource=8s
      for (final (idx, start, dur, srcIn) in [
        (1, 0, 2000000, 1000000),
        (2, 2000000, 3000000, 2000000),
        (3, 5000000, 3000000, 1000000),
      ]) {
        proj.applyEditorCommand(AddClipCommand(_clip(
          id: 'v$idx',
          trackId: 'v1',
          startUs: start,
          durationUs: dur,
          sourceInUs: srcIn,
          maxSourceDurationUs: 10000000,
          linkedGroupId: 'pair-$idx',
        )));
        proj.applyEditorCommand(AddClipCommand(_clip(
          id: 'a$idx',
          trackId: 'a1',
          kind: ClipKind.audio,
          startUs: start,
          durationUs: dur,
          sourceInUs: srcIn,
          maxSourceDurationUs: 10000000,
          linkedGroupId: 'pair-$idx',
        )));
      }

      // Create a 0.5s J-cut on Pair 2 (a2 starts at 1.5s with dur=3.5s, a1 ends at 1.5s with dur=1.5s,
      // while v1 is [0..2s] and v2 is [2..5s] -> 0.5s J-cut offset!)
      expect(proj.applyJCut('v2', leadInUs: 500000), isTrue);
      var cur = container.read(projectProvider).project;
      expect(
        cur.clipById('v2')!.timelineStartUs -
            cur.clipById('a2')!.timelineStartUs,
        500000,
      );
      expect(
        cur.clipById('a2')!.durationUs - cur.clipById('v2')!.durationUs,
        500000,
      );

      // 1) Slip Edit on Pair 2 (+400,000 us) must preserve the 0.5s J-cut start & duration offset!
      expect(proj.slipClip('v2', timelineDeltaUs: 400000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v2')!.timelineStartUs, 2000000);
      expect(cur.clipById('a2')!.timelineStartUs, 1500000);
      expect(cur.clipById('v2')!.durationUs, 3000000);
      expect(cur.clipById('a2')!.durationUs, 3500000);
      expect(
        cur.clipById('v2')!.syncOriginTimelineUs,
        equals(cur.clipById('a2')!.syncOriginTimelineUs),
      );

      // 2) Ripple Trim on Pair 2 tail (-500,000 us: v2 duration 3.0s -> 2.5s)
      //    must shorten BOTH v2 (3.0s -> 2.5s) and a2 (3.5s -> 3.0s), preserving the 0.5s J-cut!
      proj.rippleTrimClip(
        'v2',
        newStartUs: 2000000,
        newDurationUs: 2500000,
        newSourceInUs: cur.clipById('v2')!.sourceInUs,
        isHeadTrim: false,
      );
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v2')!.durationUs, 2500000);
      expect(cur.clipById('a2')!.durationUs, 3000000);
      expect(
        cur.clipById('a2')!.durationUs - cur.clipById('v2')!.durationUs,
        500000,
      );
      expect(cur.clipById('v3')!.timelineStartUs, 4500000);
      expect(cur.clipById('a3')!.timelineStartUs, 4500000);
      proj.undo();

      // 3) Roll Edit across the J-cut boundary between Pair 1 and Pair 2 (+300,000 us):
      //    Video cut rolls 2.0s -> 2.3s; Audio cut rolls 1.5s -> 1.8s (0.5s J-cut preserved!)
      expect(
        proj.rollEditClips(leftClipId: 'v1', timelineDeltaUs: 300000),
        isTrue,
      );
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v2')!.timelineStartUs, 2300000);
      expect(cur.clipById('a2')!.timelineStartUs, 1800000);
      expect(
        cur.clipById('v2')!.timelineStartUs -
            cur.clipById('a2')!.timelineStartUs,
        500000,
      );

      // 4) Slide Edit on Pair 2 (+200,000 us):
      //    v2 slides 2.3s -> 2.5s; a2 slides 1.8s -> 2.0s (0.5s J-cut preserved!)
      expect(proj.slideClip('v2', timelineDeltaUs: 200000), isTrue);
      cur = container.read(projectProvider).project;
      expect(cur.clipById('v2')!.timelineStartUs, 2500000);
      expect(cur.clipById('a2')!.timelineStartUs, 2000000);
      expect(
        cur.clipById('v2')!.timelineStartUs -
            cur.clipById('a2')!.timelineStartUs,
        500000,
      );

      // 5) Save & Reopen project with J-cut, then verify native engine export with real MP4
      final savePath = p.join(tmp.path, 'jl_cut_project.vxproj');
      expect(await proj.saveProject(saveAsPath: savePath), isTrue);

      if (engine.isNativeReady) {
        final srcMp4 = p.join(tmp.path, 'jl_src.mp4');
        final bootstrapSpec = jsonEncode({
          'outputPath': srcMp4,
          'width': 640,
          'height': 360,
          'fpsNum': 30,
          'fpsDen': 1,
          'videoBitrateKbps': 2000,
          'audioBitrateKbps': 128,
          'timeline': {
            'width': 640,
            'height': 360,
            'fpsNum': 30,
            'fpsDen': 1,
            'tracks': [
              {'id': 'v1', 'name': 'V1', 'kind': 'video', 'order': 0},
            ],
            'clips': [
              {
                'id': 'gen1',
                'trackId': 'v1',
                'kind': 'text',
                'name': 'JL Source',
                'timelineStartUs': 0,
                'durationUs': 4000000,
                'text': {'content': 'J/L Cut Native Test', 'fontSize': 32.0},
              },
            ],
          },
        });
        expect(engine.startExport(bootstrapSpec), isTrue);
        while (engine.pollExport().isRunning) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(engine.pollExport().isCompleted, isTrue);
        engine.cleanupExportJob();

        // Attach real asset to the J/L cut project and export final MP4
        final asset = MediaAsset(
          id: 'asset-1',
          name: 'jl_src.mp4',
          filePath: srcMp4,
          type: MediaAssetType.video,
          durationUs: 4000000,
          width: 640,
          height: 360,
          hasVideo: true,
          hasAudio: true,
        );
        proj.applyProjectReplacement(
          container.read(projectProvider).project.copyWith(assets: [asset]),
          label: 'Attach real asset',
        );
        final outMp4 = p.join(tmp.path, 'jl_cut_exported.mp4');
        expect(
          container.read(exportProvider.notifier).startExport(
                ExportConfig(
                  outputPath: outMp4,
                  width: 640,
                  height: 360,
                  fps: FrameRate.fps30,
                  videoBitrateKbps: 2500,
                ),
              ),
          isTrue,
        );
        for (var i = 0; i < 600; i++) {
          if (container.read(exportProvider).state >= 2) break;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(container.read(exportProvider).isCompleted, isTrue);
        final probed = await engine.probeMediaAsync(outMp4);
        expect(probed, isNotNull);
        expect(probed!.valid, isTrue);
        expect(probed.hasVideo, isTrue);
        expect(probed.hasAudio, isTrue);
      }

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
      expect(
        loaded.clipById('v2')!.timelineStartUs -
            loaded.clipById('a2')!.timelineStartUs,
        500000,
      );
      expect(
        loaded.clipById('v2')!.syncOriginTimelineUs,
        equals(loaded.clipById('a2')!.syncOriginTimelineUs),
      );
    });
  });
}
