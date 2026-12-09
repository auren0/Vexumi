import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/domain/models/track.dart';

void main() {
  group('RationalTime & Timecode', () {
    test('exact rational frame conversions avoid float drift', () {
      expect(FrameRate.fps30.frameToUs(30), 1000000);
      expect(FrameRate.fps60.frameToUs(60), 1000000);
      expect(FrameRate.fps24.frameToUs(24), 1000000);
      expect(FrameRate.fps30.usToFrame(1000000), 30);
      expect(FrameRate.fps2997.frameToUs(30000), 1001000000);
      expect(FrameRate.fps2997.usToFrame(1001000000), 30000);
      expect(formatTimecode(1500000, FrameRate.fps30), '00:00:01:15');
      expect(formatShortDuration(65500000), '01:05.5');
    });

    test('preset FPS list is numerically sorted with exact NTSC rates', () {
      final fps = FrameRate.presets.map((p) => p.value).toList();
      final sorted = [...fps]..sort();
      expect(fps, sorted);
      expect(fps.first, closeTo(23.976, 0.001));
      expect(fps.last, 120);
      expect(FrameRate.presets.contains(FrameRate.fps5994), isTrue);
      expect(FrameRate.fps23976.num, 24000);
      expect(FrameRate.fps23976.den, 1001);
      expect(FrameRate.fps23976.label, '23.976 fps');
      expect(FrameRate.fps2997.label, '29.97 fps');
      expect(FrameRate.fps5994.label, '59.94 fps');
    });
  });

  group('CommandHistory & Editing Commands', () {
    test('add, move, trim, split (with speed), delete, undo & redo', () {
      var proj = VideoProject.createDefault(id: 'p1', name: 'Test');
      final history = CommandHistory();

      const clip = TimelineClip(
        id: 'c1',
        trackId: 'v1',
        kind: ClipKind.video,
        name: 'Clip 1',
        assetId: 'a1',
        timelineStartUs: 0,
        durationUs: 4000000,
        sourceInUs: 0,
        maxSourceDurationUs: 10000000,
        speed: 2.0,
      );

      proj = history.perform(proj, AddClipCommand(clip));
      expect(proj.clips.length, 1);

      proj = history.perform(
        proj,
        MoveClipCommand(
          clipId: 'c1',
          oldTrackId: 'v1',
          oldStartUs: 0,
          newTrackId: 'v2',
          newStartUs: 1000000,
        ),
      );
      expect(proj.clipById('c1')!.trackId, 'v2');
      expect(proj.clipById('c1')!.timelineStartUs, 1000000);

      proj = history.perform(
        proj,
        TrimClipCommand(
          clipId: 'c1',
          oldStartUs: 1000000,
          oldDurationUs: 4000000,
          oldSourceInUs: 0,
          newStartUs: 1500000,
          newDurationUs: 3000000,
          newSourceInUs: 1000000,
        ),
      );
      expect(proj.clipById('c1')!.durationUs, 3000000);
      expect(proj.clipById('c1')!.sourceInUs, 1000000);

      proj = history.perform(
        proj,
        SplitClipCommand(
          originalClip: proj.clipById('c1')!,
          splitAtTimelineUs: 2500000,
          rightClipId: 'c2',
        ),
      );
      expect(proj.clips.length, 2);
      expect(proj.clipById('c1')!.durationUs, 1000000);
      // Right clip starts at 2.5s -> 1.0s into 2.0x clip -> +2.0s sourceIn offset
      expect(proj.clipById('c2')!.timelineStartUs, 2500000);
      expect(proj.clipById('c2')!.durationUs, 2000000);
      expect(proj.clipById('c2')!.sourceInUs, 3000000);

      // Undo split
      proj = history.undo(proj)!;
      expect(proj.clips.length, 1);
      expect(proj.clipById('c1')!.durationUs, 3000000);

      // Redo split
      proj = history.redo(proj)!;
      expect(proj.clips.length, 2);
      expect(proj.clipById('c2')!.sourceInUs, 3000000);

      // Delete right clip and undo
      proj = history.perform(proj, DeleteClipCommand(proj.clipById('c2')!));
      expect(proj.clips.length, 1);
      proj = history.undo(proj)!;
      expect(proj.clips.length, 2);
    });

    test('engine JSON snapshot swaps proxy video while keeping original audio', () {
      final proj = VideoProject.createDefault(id: 'p2').copyWith(
        assets: const [
          MediaAsset(
            id: 'a1',
            name: 'video.mp4',
            filePath: '/orig/video.mp4',
            proxyPath: '/cache/video_proxy.mp4',
            type: MediaAssetType.video,
            durationUs: 5000000,
            hasVideo: true,
            hasAudio: true,
          ),
        ],
        clips: const [
          TimelineClip(
            id: 'c1',
            trackId: 'v1',
            kind: ClipKind.video,
            name: 'video.mp4',
            assetId: 'a1',
            timelineStartUs: 0,
            durationUs: 2000000,
            effects: ClipEffects(brightness: 0.2, grayscale: 1.0),
            transitionIn: ClipTransition(
              kind: TransitionKind.crossDissolve,
              durationUs: 300000,
            ),
          ),
        ],
        tracks: const [
          TimelineTrack(id: 'v1', name: 'V1', kind: TrackKind.video, order: 0),
        ],
      );

      final origMap = jsonDecode(proj.toEngineTimelineJson(useProxies: false))
          as Map<String, dynamic>;
      final origClip = (origMap['clips'] as List).first as Map<String, dynamic>;
      expect(origClip['sourcePath'], '/orig/video.mp4');
      expect(origClip['audioSourcePath'], '/orig/video.mp4');

      final pxyMap = jsonDecode(proj.toEngineTimelineJson(useProxies: true))
          as Map<String, dynamic>;
      final pxyClip = (pxyMap['clips'] as List).first as Map<String, dynamic>;
      expect(pxyClip['sourcePath'], '/cache/video_proxy.mp4');
      expect(pxyClip['audioSourcePath'], '/orig/video.mp4');
      expect((pxyClip['effects'] as Map)['grayscale'], 1.0);
    });
  });
}
