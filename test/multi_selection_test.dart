import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late ProviderContainer container;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_selection_');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmp.path);
    engine = EngineController(
      initialWidth: 320,
      initialHeight: 180,
      cacheBudgetMb: 32,
    );
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    engine.dispose();
    cache.dispose();
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {
      // Best-effort cleanup; Windows can hold SQLite handles briefly.
    }
  });

  TimelineClip clip(String id, String trackId, int startUs, {int durUs = 1000000}) =>
      TimelineClip(
        id: id,
        trackId: trackId,
        kind: trackId.startsWith('a') ? ClipKind.audio : ClipKind.text,
        name: id,
        timelineStartUs: startUs,
        durationUs: durUs,
        textData: trackId.startsWith('a')
            ? null
            : const ClipTextData(content: 'text'),
      );

  void seed() {
    final notifier = container.read(projectProvider.notifier);
    notifier.newProject(name: 'Selection test');
    notifier.applyEditorCommand(AddClipCommand(clip('c1', 'v1', 0)));
    notifier.applyEditorCommand(AddClipCommand(clip('c2', 'v1', 1000000)));
    notifier.applyEditorCommand(AddClipCommand(clip('c3', 'v2', 2000000)));
    notifier.applyEditorCommand(AddClipCommand(clip('a1c', 'a1', 500000)));
  }

  test('ctrl/shift selection and ctrl+A only select unlocked clips', () {
    seed();
    final playback = container.read(playbackProvider.notifier);
    playback.selectClip('c1');
    playback.toggleClipSelection('c2');
    expect(container.read(playbackProvider).selectedClipIds, {'c1', 'c2'});

    playback.selectClip('c1');
    playback.selectClipRange('c3', ['c1', 'c2', 'c3', 'a1c']);
    expect(container.read(playbackProvider).selectedClipIds, {'c1', 'c2', 'c3'});

    final project = container.read(projectProvider.notifier);
    project.toggleTrackLock('a1');
    project.selectAllTimelineClips();
    expect(container.read(playbackProvider).selectedClipIds, {'c1', 'c2', 'c3'});
  });

  test('group duplicate, copy/paste, move and delete are single undo steps', () {
    seed();
    final project = container.read(projectProvider.notifier);
    final playback = container.read(playbackProvider.notifier);

    playback.selectClip('c1');
    playback.toggleClipSelection('c2');
    final beforeDuplicate = container.read(projectProvider).project.clips.length;
    project.duplicateSelectedClips();
    expect(container.read(projectProvider).project.clips.length,
        beforeDuplicate + 2);
    project.undo();
    expect(container.read(projectProvider).project.clips.length,
        beforeDuplicate);
    project.redo();

    project.copySelectedClips();
    playback.seekUs(5000000);
    final beforePaste = container.read(projectProvider).project.clips.length;
    project.pasteClipsAtPlayhead();
    final pasted = container
        .read(projectProvider)
        .project
        .clips
        .where((c) => c.timelineStartUs >= 5000000)
        .toList();
    expect(container.read(projectProvider).project.clips.length, beforePaste + 2);
    expect(pasted.length, 2);
    expect(pasted[0].timelineStartUs, 5000000);
    expect(pasted[1].timelineStartUs, 6000000);

    playback.selectClip('c1');
    playback.toggleClipSelection('c2');
    project.moveSelectedClips({
      'c1': (trackId: 'v2', startUs: 4000000),
      'c2': (trackId: 'v2', startUs: 5000000),
    });
    final moved = container.read(projectProvider).project;
    expect(moved.clipById('c1')!.trackId, 'v2');
    expect(moved.clipById('c1')!.timelineStartUs, 4000000);
    expect(moved.clipById('c2')!.timelineStartUs, 5000000);
    project.undo();
    final restored = container.read(projectProvider).project;
    expect(restored.clipById('c1')!.trackId, 'v1');

    playback.selectClip('c1');
    playback.toggleClipSelection('c2');
    project.deleteSelectedClips();
    expect(container.read(projectProvider).project.clipById('c1'), isNull);
    expect(container.read(projectProvider).project.clipById('c2'), isNull);
    project.undo();
    expect(container.read(projectProvider).project.clipById('c1'), isNotNull);
  });

  test('group move skips locked tracks and never creates negative times', () {
    seed();
    final project = container.read(projectProvider.notifier);
    final playback = container.read(playbackProvider.notifier);
    project.toggleTrackLock('a1');
    playback.selectClip('c1');
    playback.toggleClipSelection('a1c');

    project.moveSelectedClips({
      'c1': (trackId: 'v1', startUs: 0),
      'a1c': (trackId: 'a1', startUs: -500000),
    });
    final state = container.read(projectProvider).project;
    expect(state.clipById('c1')!.timelineStartUs, 0);
    // The locked track was not modified (still at its original position).
    expect(state.clipById('a1c')!.timelineStartUs, 500000);
  });

  test('track duplicate, reorder and delete keep one undo step', () {
    seed();
    final project = container.read(projectProvider.notifier);
    final beforeTracks = container.read(projectProvider).project.tracks.length;

    project.duplicateTracks({'v1'});
    final duplicated = container.read(projectProvider).project;
    expect(duplicated.tracks.length, beforeTracks + 1);
    final copy = duplicated.tracks.lastWhere((t) => t.name == 'Video 1 Copy');
    expect(duplicated.clips.where((c) => c.trackId == copy.id).length, 2);
    project.undo();
    expect(container.read(projectProvider).project.tracks.length, beforeTracks);

    project.reorderTrack('a1', 'v1');
    final reordered = container.read(projectProvider).project.tracks;
    expect(reordered.first.id, 'a1');
    for (var i = 0; i < reordered.length; i++) {
      expect(reordered[i].order, i);
    }
    project.undo();
    expect(container.read(projectProvider).project.tracks.first.id, 'v1');

    project.deleteTracks({'v1'});
    final deleted = container.read(projectProvider).project;
    expect(deleted.tracks.any((t) => t.id == 'v1'), isFalse);
    expect(deleted.clips.any((c) => c.trackId == 'v1'), isFalse);
    project.undo();
    final restored = container.read(projectProvider).project;
    expect(restored.tracks.any((t) => t.id == 'v1'), isTrue);
    expect(restored.clips.where((c) => c.trackId == 'v1').length, 2);
  });
}
