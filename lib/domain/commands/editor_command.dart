import 'dart:math' as math;
import '../../core/time/rational_time.dart';
import '../models/clip.dart';
import '../models/effects.dart';
import '../models/project.dart';
import '../models/track.dart';

abstract class EditorCommand {
  String get label;
  VideoProject execute(VideoProject project);
  VideoProject undo(VideoProject project);
}

class CommandHistory {
  final List<EditorCommand> _undoStack = [];
  final List<EditorCommand> _redoStack = [];
  static const int maxDepth = 150;

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;
  String? get nextUndoLabel => _undoStack.isNotEmpty ? _undoStack.last.label : null;
  String? get nextRedoLabel => _redoStack.isNotEmpty ? _redoStack.last.label : null;

  VideoProject perform(VideoProject project, EditorCommand command) {
    final next = command.execute(project);
    _undoStack.add(command);
    if (_undoStack.length > maxDepth) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
    return next;
  }

  VideoProject? undo(VideoProject project) {
    if (_undoStack.isEmpty) return null;
    final cmd = _undoStack.removeLast();
    final prev = cmd.undo(project);
    _redoStack.add(cmd);
    return prev;
  }

  VideoProject? redo(VideoProject project) {
    if (_redoStack.isEmpty) return null;
    final cmd = _redoStack.removeLast();
    final next = cmd.execute(project);
    _undoStack.add(cmd);
    return next;
  }

  void clear() {
    _undoStack.clear();
    _redoStack.clear();
  }
}

class AddClipCommand implements EditorCommand {
  AddClipCommand(this.clip);
  final TimelineClip clip;

  @override
  String get label => 'Add clip ${clip.name}';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(clips: [...project.clips, clip]);
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      clips: project.clips.where((c) => c.id != clip.id).toList(),
    );
  }
}

class DeleteClipCommand implements EditorCommand {
  DeleteClipCommand(this.clip);
  final TimelineClip clip;

  @override
  String get label => 'Delete clip ${clip.name}';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      clips: project.clips.where((c) => c.id != clip.id).toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(clips: [...project.clips, clip]);
  }
}

class MoveClipCommand implements EditorCommand {
  MoveClipCommand({
    required this.clipId,
    required this.oldTrackId,
    required this.oldStartUs,
    required this.newTrackId,
    required this.newStartUs,
  });

  final String clipId;
  final String oldTrackId;
  final int oldStartUs;
  final String newTrackId;
  final int newStartUs;

  @override
  String get label => 'Move clip';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      clips: project.clips
          .map((c) => c.id == clipId
              ? c.copyWith(
                  trackId: newTrackId,
                  timelineStartUs: newStartUs < 0 ? 0 : newStartUs,
                )
              : c)
          .toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      clips: project.clips
          .map((c) => c.id == clipId
              ? c.copyWith(trackId: oldTrackId, timelineStartUs: oldStartUs)
              : c)
          .toList(),
    );
  }
}

class TrimClipCommand implements EditorCommand {
  TrimClipCommand({
    required this.clipId,
    required this.oldStartUs,
    required this.oldDurationUs,
    required this.oldSourceInUs,
    required this.newStartUs,
    required this.newDurationUs,
    required this.newSourceInUs,
  });

  final String clipId;
  final int oldStartUs;
  final int oldDurationUs;
  final int oldSourceInUs;
  final int newStartUs;
  final int newDurationUs;
  final int newSourceInUs;
  ClipTransform? _oldTransform;

  @override
  String get label => 'Trim clip';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      clips: project.clips.map((c) {
        if (c.id != clipId) return c;
        _oldTransform ??= c.transform;
        final startDeltaUs =
            (c.kind == ClipKind.video || c.kind == ClipKind.audio) &&
                    c.speed > 0 &&
                    newSourceInUs != oldSourceInUs
                ? ((newSourceInUs - oldSourceInUs) / c.speed).round()
                : (newStartUs - oldStartUs);
        final nextTransform = c.transform.hasAnyKeyframes
            ? c.transform.trimKeyframesToRange(
                startDeltaUs: startDeltaUs,
                newDurationUs: newDurationUs,
              )
            : c.transform;
        return c.copyWith(
          timelineStartUs: newStartUs,
          durationUs: newDurationUs,
          sourceInUs: newSourceInUs,
          transform: nextTransform,
        );
      }).toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      clips: project.clips
          .map((c) => c.id == clipId
              ? c.copyWith(
                  timelineStartUs: oldStartUs,
                  durationUs: oldDurationUs,
                  sourceInUs: oldSourceInUs,
                  transform: _oldTransform ?? c.transform,
                )
              : c)
          .toList(),
    );
  }
}

class SplitClipCommand implements EditorCommand {
  SplitClipCommand({
    required this.originalClip,
    required this.splitAtTimelineUs,
    required this.rightClipId,
  });

  final TimelineClip originalClip;
  final int splitAtTimelineUs;
  final String rightClipId;

  @override
  String get label => 'Split clip';

  @override
  VideoProject execute(VideoProject project) {
    final leftDur = splitAtTimelineUs - originalClip.timelineStartUs;
    final rightDur = originalClip.timelineEndUs - splitAtTimelineUs;
    if (leftDur < 40000 || rightDur < 40000) return project;

    final leftClip = originalClip.copyWith(
      durationUs: leftDur,
      transform: originalClip.transform.hasAnyKeyframes
          ? originalClip.transform.trimKeyframesToRange(
              startDeltaUs: 0,
              newDurationUs: leftDur,
            )
          : originalClip.transform,
    );
    final rightSourceOffset = originalClip.kind == ClipKind.image ||
            originalClip.kind == ClipKind.text
        ? 0
        : (leftDur * originalClip.speed).round();
    final rightClip = originalClip.copyWith(
      id: rightClipId,
      timelineStartUs: splitAtTimelineUs,
      durationUs: rightDur,
      sourceInUs: originalClip.sourceInUs + rightSourceOffset,
      transform: originalClip.transform.hasAnyKeyframes
          ? originalClip.transform.trimKeyframesToRange(
              startDeltaUs: leftDur,
              newDurationUs: rightDur,
            )
          : originalClip.transform,
    );

    final nextClips = <TimelineClip>[];
    for (final c in project.clips) {
      if (c.id == originalClip.id) {
        nextClips.add(leftClip);
        nextClips.add(rightClip);
      } else {
        nextClips.add(c);
      }
    }
    return project.copyWith(clips: nextClips);
  }

  @override
  VideoProject undo(VideoProject project) {
    final nextClips = <TimelineClip>[];
    for (final c in project.clips) {
      if (c.id == originalClip.id) {
        nextClips.add(originalClip);
      } else if (c.id != rightClipId) {
        nextClips.add(c);
      }
    }
    return project.copyWith(clips: nextClips);
  }
}

class UpdateClipCommand implements EditorCommand {
  UpdateClipCommand({
    required this.before,
    required this.after,
    String? description,
  }) : _label = description ?? 'Update clip';

  final TimelineClip before;
  final TimelineClip after;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      clips: project.clips.map((c) => c.id == after.id ? after : c).toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      clips: project.clips.map((c) => c.id == before.id ? before : c).toList(),
    );
  }
}

class AddTrackCommand implements EditorCommand {
  AddTrackCommand(this.track);
  final TimelineTrack track;

  @override
  String get label => 'Add track ${track.name}';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(tracks: [...project.tracks, track]);
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      tracks: project.tracks.where((t) => t.id != track.id).toList(),
    );
  }
}

class UpdateTrackCommand implements EditorCommand {
  UpdateTrackCommand({required this.before, required this.after});
  final TimelineTrack before;
  final TimelineTrack after;

  @override
  String get label => 'Update track ${after.name}';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      tracks: project.tracks.map((t) => t.id == after.id ? after : t).toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      tracks: project.tracks.map((t) => t.id == before.id ? before : t).toList(),
    );
  }
}

class SetMasterVolumeCommand implements EditorCommand {
  const SetMasterVolumeCommand({required this.before, required this.after});

  final (double, bool) before;
  final (double, bool) after;

  @override
  String get label => 'Master Project Volume';

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(masterVolume: after.$1, masterMuted: after.$2);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(masterVolume: before.$1, masterMuted: before.$2);
}

class UpdateProjectSettingsCommand implements EditorCommand {
  UpdateProjectSettingsCommand({
    required this.oldName,
    required this.oldWidth,
    required this.oldHeight,
    required this.oldFps,
    required this.newName,
    required this.newWidth,
    required this.newHeight,
    required this.newFps,
  });

  final String oldName;
  final int oldWidth;
  final int oldHeight;
  final FrameRate oldFps;
  final String newName;
  final int newWidth;
  final int newHeight;
  final FrameRate newFps;

  @override
  String get label => 'Update project settings';

  @override
  VideoProject execute(VideoProject project) => project.copyWith(
        name: newName,
        width: newWidth,
        height: newHeight,
        fps: newFps,
      );

  @override
  VideoProject undo(VideoProject project) => project.copyWith(
        name: oldName,
        width: oldWidth,
        height: oldHeight,
        fps: oldFps,
      );
}

class RelinkAssetCommand implements EditorCommand {
  RelinkAssetCommand({
    required this.assetId,
    required this.oldPath,
    required this.newPath,
    required this.newName,
    this.newDurationUs,
  });

  final String assetId;
  final String oldPath;
  final String newPath;
  final String newName;
  final int? newDurationUs;

  @override
  String get label => 'Relink $newName';

  @override
  VideoProject execute(VideoProject project) {
    return project.copyWith(
      assets: project.assets
          .map((a) => a.id == assetId
              ? a.copyWith(
                  filePath: newPath,
                  name: newName,
                  durationUs: newDurationUs ?? a.durationUs,
                  isMissing: false,
                )
              : a)
          .toList(),
    );
  }

  @override
  VideoProject undo(VideoProject project) {
    return project.copyWith(
      assets: project.assets
          .map((a) => a.id == assetId
              ? a.copyWith(filePath: oldPath, isMissing: true)
              : a)
          .toList(),
    );
  }
}

class BatchEditorCommand implements EditorCommand {
  BatchEditorCommand({
    required this.commands,
    required this.label,
  });

  final List<EditorCommand> commands;
  @override
  final String label;

  @override
  VideoProject execute(VideoProject project) {
    var cur = project;
    for (final cmd in commands) {
      cur = cmd.execute(cur);
    }
    return cur;
  }

  @override
  VideoProject undo(VideoProject project) {
    var cur = project;
    for (var i = commands.length - 1; i >= 0; i--) {
      cur = commands[i].undo(cur);
    }
    return cur;
  }
}

class ReplaceProjectSnapshotCommand implements EditorCommand {
  ReplaceProjectSnapshotCommand({
    required this.before,
    required this.after,
    required this.label,
  });

  final VideoProject before;
  final VideoProject after;
  @override
  final String label;

  @override
  VideoProject execute(VideoProject project) => after;

  @override
  VideoProject undo(VideoProject project) => before;
}

/// Deterministic rules for professional Ripple Delete, Ripple Trim, interval
/// unions, and linked audio/video synchronization.
class RippleEditRules {
  const RippleEditRules._();

  /// Merges any overlapping or adjacent `[startUs, endUs)` time intervals so
  /// multi-clip ripple operations never shift downstream material twice.
  static List<({int startUs, int endUs})> mergeTimeIntervals(
    Iterable<({int startUs, int endUs})> intervals,
  ) {
    final valid = intervals
        .where((iv) => iv.endUs > iv.startUs)
        .toList(growable: false)
      ..sort((a, b) {
        final cmp = a.startUs.compareTo(b.startUs);
        return cmp != 0 ? cmp : a.endUs.compareTo(b.endUs);
      });
    if (valid.isEmpty) return const [];

    final merged = <({int startUs, int endUs})>[valid.first];
    for (var i = 1; i < valid.length; i++) {
      final cur = merged.last;
      final next = valid[i];
      if (next.startUs <= cur.endUs) {
        merged[merged.length - 1] = (
          startUs: cur.startUs,
          endUs: math.max(cur.endUs, next.endUs),
        );
      } else {
        merged.add(next);
      }
    }
    return merged;
  }

  /// Resolves all clips linked to [seed]:
  /// - If [seed.unlinked] is true, returns `[seed]` (explicitly unlinked).
  /// - If [seed.linkedGroupId] is non-empty, returns all non-unlinked clips
  ///   with the same `linkedGroupId` (preserved even when J/L cuts give video
  ///   and audio different start/duration/sourceInUs values).
  /// - Otherwise, detects an implicit synchronized A/V pair on opposite tracks
  ///   sharing the same `assetId` and `speed`, overlapping in timeline time,
  ///   and phase-locked in source content (`syncOriginTimelineUs` within 1
  ///   frame tolerance). Picks at most one partner per opposite track so
  ///   unrelated cuts from the same asset are never falsely grouped.
  static List<TimelineClip> resolveLinkedGroup(
    VideoProject project,
    TimelineClip seed,
  ) {
    if (seed.unlinked) return <TimelineClip>[seed];

    final groupId = seed.linkedGroupId;
    if (groupId != null && groupId.isNotEmpty) {
      final group = project.clips
          .where((c) => !c.unlinked && c.linkedGroupId == groupId)
          .toList(growable: false);
      return group.isEmpty ? <TimelineClip>[seed] : group;
    }

    if (seed.assetId != null &&
        seed.assetId!.isNotEmpty &&
        (seed.kind == ClipKind.video || seed.kind == ClipKind.audio)) {
      final syncToleranceUs = math.max(2000, project.fps.frameDurationUs);
      final seedOriginUs = seed.syncOriginTimelineUs;
      final candidatesByTrack = <String, TimelineClip>{};

      for (final c in project.clips) {
        if (c.id == seed.id || c.unlinked) continue;
        if (c.linkedGroupId != null && c.linkedGroupId!.isNotEmpty) {
          continue;
        }
        final isOppositeAv = (seed.kind == ClipKind.video &&
                c.kind == ClipKind.audio) ||
            (seed.kind == ClipKind.audio && c.kind == ClipKind.video);
        if (!isOppositeAv || c.assetId != seed.assetId) continue;
        if ((c.speed - seed.speed).abs() >= 1e-6) continue;

        final overlapStart = math.max(seed.timelineStartUs, c.timelineStartUs);
        final overlapEnd = math.min(seed.timelineEndUs, c.timelineEndUs);
        if (overlapEnd <= overlapStart) continue;

        final phaseDiffUs = (c.syncOriginTimelineUs - seedOriginUs).abs();
        if (phaseDiffUs > syncToleranceUs) continue;

        final existing = candidatesByTrack[c.trackId];
        if (existing == null ||
            (c.syncOriginTimelineUs - seedOriginUs).abs() <
                (existing.syncOriginTimelineUs - seedOriginUs).abs()) {
          candidatesByTrack[c.trackId] = c;
        }
      }

      if (candidatesByTrack.isNotEmpty) {
        return <TimelineClip>[seed, ...candidatesByTrack.values];
      }
    }

    return <TimelineClip>[seed];
  }

  /// Resolves all clips belonging to [seed]'s user clip group (`seed.groupId`).
  ///
  /// Clip grouping (`groupId`) is distinct from A/V link (`linkedGroupId`):
  /// - If [includeLinkedAv] is false (default), returns only the clips sharing
  ///   `seed.groupId` (or `[seed]` if ungrouped).
  /// - If [includeLinkedAv] is true (used when moving a clip), transitively
  ///   expands both `groupId` peers and `resolveLinkedGroup` A/V partners so
  ///   moving any member moves the entire group while preserving J/L cut offsets.
  static List<TimelineClip> resolveClipGroup(
    VideoProject project,
    TimelineClip seed, {
    bool includeLinkedAv = false,
  }) {
    final resultById = <String, TimelineClip>{seed.id: seed};
    final gid = seed.groupId;
    if (gid != null && gid.isNotEmpty) {
      for (final c in project.clips) {
        if (c.groupId == gid) {
          resultById[c.id] = c;
        }
      }
    }
    if (!includeLinkedAv) {
      return resultById.values.toList(growable: false);
    }

    var changed = true;
    while (changed) {
      changed = false;
      final current = resultById.values.toList(growable: false);
      for (final member in current) {
        final linked = resolveLinkedGroup(project, member);
        for (final l in linked) {
          if (!resultById.containsKey(l.id)) {
            resultById[l.id] = l;
            changed = true;
          }
          final lgid = l.groupId;
          if (lgid != null && lgid.isNotEmpty) {
            for (final peer in project.clips) {
              if (peer.groupId == lgid && !resultById.containsKey(peer.id)) {
                resultById[peer.id] = peer;
                changed = true;
              }
            }
          }
        }
      }
    }
    return resultById.values.toList(growable: false);
  }

  /// Computes the cumulative duration of merged intervals in [unionIntervals]
  /// that lie before [timestampUs].
  static int cumulativeGapBeforeUs(
    int timestampUs,
    List<({int startUs, int endUs})> unionIntervals,
  ) {
    var total = 0;
    for (final iv in unionIntervals) {
      if (iv.startUs >= timestampUs) break;
      final overlapEnd = math.min(timestampUs, iv.endUs);
      if (overlapEnd > iv.startUs) {
        total += overlapEnd - iv.startUs;
      }
    }
    return total;
  }

  /// Computes the resulting clip list for a Ripple Delete of [selectedClipIds].
  ///
  /// - Clips on locked tracks are never deleted and never shifted.
  /// - Linked A/V partners on unlocked tracks are deleted/shifted together.
  /// - Multiple selected clips across one or more tracks use the merged union
  ///   of their time intervals so downstream clips are never double-shifted.
  /// - No clip can be shifted to a negative timestamp or past an earlier
  ///   surviving clip on the same track.
  static List<TimelineClip> computeRippleDeleteClips(
    VideoProject project,
    Set<String> selectedClipIds,
  ) {
    if (selectedClipIds.isEmpty) return project.clips;

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();

    final deletedIds = <String>{};
    final deletedClips = <TimelineClip>[];
    for (final id in selectedClipIds) {
      final clip = project.clipById(id);
      if (clip == null || lockedTrackIds.contains(clip.trackId)) continue;
      final group = resolveLinkedGroup(project, clip);
      for (final member in group) {
        if (lockedTrackIds.contains(member.trackId)) continue;
        if (deletedIds.add(member.id)) {
          deletedClips.add(member);
        }
      }
    }
    if (deletedClips.isEmpty) return project.clips;

    final unionIntervals = mergeTimeIntervals(
      deletedClips.map(
        (c) => (startUs: c.timelineStartUs, endUs: c.timelineEndUs),
      ),
    );
    if (unionIntervals.isEmpty) return project.clips;

    final surviving = project.clips
        .where((c) => !deletedIds.contains(c.id))
        .toList(growable: false);

    // Sort surviving clips chronologically so per-track non-overlap bounds can
    // be computed deterministically from left to right.
    final sortedSurviving = [...surviving]
      ..sort((a, b) {
        final cmp = a.timelineStartUs.compareTo(b.timelineStartUs);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });

    final prevEndByTrack = <String, int>{};
    final shiftedById = <String, TimelineClip>{};
    final processedIds = <String>{};

    for (final clip in sortedSurviving) {
      if (processedIds.contains(clip.id)) continue;

      if (lockedTrackIds.contains(clip.trackId)) {
        processedIds.add(clip.id);
        shiftedById[clip.id] = clip;
        prevEndByTrack[clip.trackId] = math.max(
          prevEndByTrack[clip.trackId] ?? 0,
          clip.timelineEndUs,
        );
        continue;
      }

      // Resolve surviving linked partners so linked A/V clips always shift by
      // the exact same delta and never desynchronize.
      final group = resolveLinkedGroup(project, clip)
          .where((m) => !deletedIds.contains(m.id))
          .toList(growable: false);

      var groupShiftUs = 1 << 60;
      for (final member in group) {
        if (lockedTrackIds.contains(member.trackId)) {
          groupShiftUs = 0;
          break;
        }
        final rawShift =
            cumulativeGapBeforeUs(member.timelineStartUs, unionIntervals);
        final prevEnd = prevEndByTrack[member.trackId] ?? 0;
        final maxSafeShift = math.max(0, member.timelineStartUs - prevEnd);
        final allowed = math.min(rawShift, maxSafeShift);
        if (allowed < groupShiftUs) {
          groupShiftUs = allowed;
        }
      }
      if (groupShiftUs == (1 << 60) || groupShiftUs < 0) {
        groupShiftUs = 0;
      }

      for (final member in group) {
        processedIds.add(member.id);
        final newStart = lockedTrackIds.contains(member.trackId)
            ? member.timelineStartUs
            : math.max(0, member.timelineStartUs - groupShiftUs);
        final updated = newStart == member.timelineStartUs
            ? member
            : member.copyWith(timelineStartUs: newStart);
        shiftedById[member.id] = updated;
        prevEndByTrack[member.trackId] = math.max(
          prevEndByTrack[member.trackId] ?? 0,
          updated.timelineEndUs,
        );
      }
    }

    // Preserve original relative clip list ordering in project.clips.
    return surviving
        .map((c) => shiftedById[c.id] ?? c)
        .toList(growable: false);
  }

  /// Computes the resulting clip list for a Ripple Trim on [clipId].
  ///
  /// Supports both head trim ([isHeadTrim] = true, trimming the in-point and
  /// closing the head gap so the trimmed clip remains anchored at its original
  /// `timelineStartUs`) and tail trim ([isHeadTrim] = false, trimming the
  /// out-point). All subsequent clips on unlocked tracks shift by the exact
  /// frame-accurate duration change `newDurationUs - oldDurationUs` while
  /// preserving linked A/V sync and respecting locked tracks and source media
  /// boundaries.
  static List<TimelineClip> computeRippleTrimClips(
    VideoProject project, {
    required String clipId,
    required int newStartUs,
    required int newDurationUs,
    required int newSourceInUs,
    bool isHeadTrim = false,
  }) {
    final target = project.clipById(clipId);
    if (target == null) return project.clips;

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    if (lockedTrackIds.contains(target.trackId)) return project.clips;

    final linkedGroup = resolveLinkedGroup(project, target);
    // If any linked partner is on a locked track, do not allow breaking sync.
    if (linkedGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
      return project.clips;
    }

    final fps = project.fps;
    final minDurUs = math.max(80000, fps.frameDurationUs);

    // Determine whether this is a head trim (either explicitly flagged or
    // inferred from start/sourceIn change).
    final effectiveHeadTrim = isHeadTrim ||
        newStartUs != target.timelineStartUs ||
        newSourceInUs != target.sourceInUs;

    var clampedDur = math.max(minDurUs, fps.snapToFrameUs(newDurationUs));
    var deltaDurUs = clampedDur - target.durationUs;

    if (effectiveHeadTrim) {
      // trimInUs > 0 means shortening from the start; < 0 means extending head.
      var trimInUs = -deltaDurUs;
      for (final m in linkedGroup) {
        // Every member must retain at least minDurUs.
        final maxTrimInForMinDur = m.durationUs - minDurUs;
        if (trimInUs > maxTrimInForMinDur) {
          trimInUs = fps.snapToFrameUs(maxTrimInForMinDur);
        }
        if (m.kind == ClipKind.video || m.kind == ClipKind.audio) {
          final minTrimInFromZero = -(m.sourceInUs / m.speed).floor();
          if (trimInUs < minTrimInFromZero) {
            trimInUs = fps.snapToFrameUs(minTrimInFromZero);
          }
          final maxTotalTimeline =
              (m.maxSourceDurationUs / m.speed).floor();
          final minTrimInFromMax = m.durationUs - maxTotalTimeline;
          if (maxTotalTimeline >= minDurUs && trimInUs < minTrimInFromMax) {
            trimInUs = fps.snapToFrameUs(minTrimInFromMax);
          }
        }
      }
      deltaDurUs = -trimInUs;
    } else {
      for (final m in linkedGroup) {
        final minDeltaForMinDur = minDurUs - m.durationUs;
        if (deltaDurUs < minDeltaForMinDur) {
          deltaDurUs = fps.snapToFrameUs(minDeltaForMinDur);
        }
        if (m.kind == ClipKind.video || m.kind == ClipKind.audio) {
          final maxTimelineFromSource =
              ((m.maxSourceDurationUs - m.sourceInUs) / m.speed).floor();
          if (maxTimelineFromSource >= minDurUs) {
            final maxDeltaForSource =
                fps.snapToFrameUs(maxTimelineFromSource) - m.durationUs;
            if (deltaDurUs > maxDeltaForSource) {
              deltaDurUs = maxDeltaForSource;
            }
          }
        }
      }
    }

    if (deltaDurUs == 0) return project.clips;

    final pivotStartUs = target.timelineStartUs;
    final pivotOldEndUs = target.timelineEndUs;
    final groupIds = linkedGroup.map((m) => m.id).toSet();
    final groupTrackIds = linkedGroup.map((m) => m.trackId).toSet();

    final updatedById = <String, TimelineClip>{};
    final prevEndByTrack = <String, int>{};

    // Update the trimmed clip and its linked partners by deltaDurUs so any
    // existing J-cut or L-cut duration/start offset between video and audio
    // is strictly preserved.
    final trimInTimelineUs = -deltaDurUs;
    for (final m in linkedGroup) {
      final int memberSrcIn;
      if (effectiveHeadTrim &&
          (m.kind == ClipKind.video || m.kind == ClipKind.audio)) {
        memberSrcIn = math.max(
          0,
          m.sourceInUs + (trimInTimelineUs * m.speed).round(),
        );
      } else {
        memberSrcIn = m.sourceInUs;
      }
      final nextMemberDur = math.max(minDurUs, m.durationUs + deltaDurUs);
      final trimmed = m.copyWith(
        timelineStartUs: m.timelineStartUs,
        durationUs: nextMemberDur,
        sourceInUs: memberSrcIn,
        transform: m.transform.hasAnyKeyframes
            ? m.transform.trimKeyframesToRange(
                startDeltaUs: effectiveHeadTrim ? trimInTimelineUs : 0,
                newDurationUs: nextMemberDur,
              )
            : m.transform,
      );
      updatedById[m.id] = trimmed;
    }

    // Sort all clips chronologically to propagate ripple shift safely.
    final sortedClips = [...project.clips]
      ..sort((a, b) {
        final cmp = a.timelineStartUs.compareTo(b.timelineStartUs);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });

    final processedIds = <String>{};
    for (final clip in sortedClips) {
      if (processedIds.contains(clip.id)) continue;

      if (groupIds.contains(clip.id)) {
        processedIds.add(clip.id);
        final trimmed = updatedById[clip.id]!;
        prevEndByTrack[clip.trackId] = math.max(
          prevEndByTrack[clip.trackId] ?? 0,
          trimmed.timelineEndUs,
        );
        continue;
      }

      if (lockedTrackIds.contains(clip.trackId)) {
        processedIds.add(clip.id);
        updatedById[clip.id] = clip;
        prevEndByTrack[clip.trackId] = math.max(
          prevEndByTrack[clip.trackId] ?? 0,
          clip.timelineEndUs,
        );
        continue;
      }

      final downstreamGroup = resolveLinkedGroup(project, clip)
          .where((m) => !groupIds.contains(m.id))
          .toList(growable: false);

      // A downstream group shifts if its members lie at or after the trimmed
      // clip's original end (or after its start on the trimmed clip's track).
      final isDownstream = downstreamGroup.any(
        (m) =>
            m.timelineStartUs >= pivotOldEndUs ||
            (groupTrackIds.contains(m.trackId) &&
                m.timelineStartUs > pivotStartUs),
      );

      if (!isDownstream ||
          downstreamGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
        for (final m in downstreamGroup) {
          processedIds.add(m.id);
          updatedById[m.id] = m;
          prevEndByTrack[m.trackId] = math.max(
            prevEndByTrack[m.trackId] ?? 0,
            m.timelineEndUs,
          );
        }
        continue;
      }

      var appliedDelta = deltaDurUs;
      if (appliedDelta < 0) {
        // Clamp leftward shift so no member collides with an earlier clip on
        // its own track or drops below 0.
        for (final m in downstreamGroup) {
          final prevEnd = prevEndByTrack[m.trackId] ?? 0;
          final minDelta = prevEnd - m.timelineStartUs; // <= 0
          if (appliedDelta < minDelta) {
            appliedDelta = minDelta;
          }
        }
      }

      for (final m in downstreamGroup) {
        processedIds.add(m.id);
        final nextStart = math.max(0, m.timelineStartUs + appliedDelta);
        final shifted = nextStart == m.timelineStartUs
            ? m
            : m.copyWith(timelineStartUs: nextStart);
        updatedById[m.id] = shifted;
        prevEndByTrack[m.trackId] = math.max(
          prevEndByTrack[m.trackId] ?? 0,
          shifted.timelineEndUs,
        );
      }
    }

    return project.clips
        .map((c) => updatedById[c.id] ?? c)
        .toList(growable: false);
  }

  /// Computes a frame-accurate Slip Edit on [clipId] by shifting the used
  /// media window (`sourceInUs`) without changing `timelineStartUs` or
  /// `durationUs`.
  ///
  /// Accepts either [timelineDeltaUs] (signed shift in timeline microseconds,
  /// scaled by each member's `speed`) or [newSourceInUs] (target `sourceInUs`
  /// for [clipId]). Preserves linked audio/video synchronization and respects
  /// locked tracks and source media `[0, maxSourceDurationUs]` bounds.
  static ({
    List<TimelineClip> clips,
    bool canEdit,
    String? blockedReasonRu,
    String? blockedReasonEn,
  }) computeSlipEditClips(
    VideoProject project, {
    required String clipId,
    int? timelineDeltaUs,
    int? newSourceInUs,
  }) {
    final target = project.clipById(clipId);
    if (target == null) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu: 'Клип не найден.',
        blockedReasonEn: 'Clip not found.',
      );
    }

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final linkedGroup = resolveLinkedGroup(project, target);
    if (linkedGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Slip Edit недоступен: дорожка клипа или связанной дорожки заблокирована.',
        blockedReasonEn:
            'Slip Edit unavailable: clip track or linked track is locked.',
      );
    }

    final mediaMembers = linkedGroup
        .where((m) => m.kind == ClipKind.video || m.kind == ClipKind.audio)
        .toList(growable: false);
    if (mediaMembers.isEmpty) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Slip Edit применим только к видео- и аудиоклипам с исходным медиафайлом.',
        blockedReasonEn:
            'Slip Edit only applies to video and audio clips with source media.',
      );
    }

    final fps = project.fps;
    final int requestedTimelineDeltaUs;
    if (timelineDeltaUs != null) {
      requestedTimelineDeltaUs = timelineDeltaUs;
    } else if (newSourceInUs != null) {
      requestedTimelineDeltaUs =
          ((newSourceInUs - target.sourceInUs) / target.speed).round();
    } else {
      requestedTimelineDeltaUs = 0;
    }

    // Snap signed timeline delta to exact frame boundary.
    final sign = requestedTimelineDeltaUs < 0 ? -1 : 1;
    var deltaTimelineUs =
        sign * fps.snapToFrameUs(requestedTimelineDeltaUs.abs());

    // Clamp deltaTimelineUs against [0, maxSourceDurationUs] for every member
    // in the linked group so linked audio/video never desynchronize.
    var minDeltaTimelineUs = -(1 << 60);
    var maxDeltaTimelineUs = 1 << 60;
    for (final m in mediaMembers) {
      final usedSourceUs = (m.durationUs * m.speed).round();
      final maxAllowedSourceIn =
          math.max(0, m.maxSourceDurationUs - usedSourceUs);
      final memberMinTimelineDelta = -(m.sourceInUs / m.speed).floor();
      final memberMaxTimelineDelta =
          ((maxAllowedSourceIn - m.sourceInUs) / m.speed).floor();
      if (memberMinTimelineDelta > minDeltaTimelineUs) {
        minDeltaTimelineUs = memberMinTimelineDelta;
      }
      if (memberMaxTimelineDelta < maxDeltaTimelineUs) {
        maxDeltaTimelineUs = memberMaxTimelineDelta;
      }
    }

    if (minDeltaTimelineUs > maxDeltaTimelineUs) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
      );
    }

    deltaTimelineUs =
        deltaTimelineUs.clamp(minDeltaTimelineUs, maxDeltaTimelineUs);
    final sgn2 = deltaTimelineUs < 0 ? -1 : 1;
    deltaTimelineUs = sgn2 * fps.snapToFrameUs(deltaTimelineUs.abs());
    deltaTimelineUs =
        deltaTimelineUs.clamp(minDeltaTimelineUs, maxDeltaTimelineUs);

    final updatedById = <String, TimelineClip>{};
    for (final m in mediaMembers) {
      final usedSourceUs = (m.durationUs * m.speed).round();
      final maxAllowedSourceIn =
          math.max(0, m.maxSourceDurationUs - usedSourceUs);
      final nextSourceIn = (m.sourceInUs + (deltaTimelineUs * m.speed).round())
          .clamp(0, maxAllowedSourceIn);
      if (nextSourceIn != m.sourceInUs) {
        updatedById[m.id] = m.copyWith(sourceInUs: nextSourceIn);
      }
    }

    if (updatedById.isEmpty) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
      );
    }

    return (
      clips: project.clips
          .map((c) => updatedById[c.id] ?? c)
          .toList(growable: false),
      canEdit: true,
      blockedReasonRu: null,
      blockedReasonEn: null,
    );
  }

  /// Helper that sorts clips on [trackId] chronologically.
  static List<TimelineClip> _clipsOnTrackSorted(
    VideoProject project,
    String trackId,
  ) {
    return project.clips
        .where((c) => c.trackId == trackId)
        .toList(growable: false)
      ..sort((a, b) {
        final cmp = a.timelineStartUs.compareTo(b.timelineStartUs);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
  }

  /// Computes a frame-accurate Slide Edit on [clipId] between its adjacent
  /// left and right neighbors on the same track (and across any linked A/V
  /// partner tracks).
  ///
  /// - Middle clip [clipId] moves by clamped timeline delta while keeping its
  ///   `durationUs` and `sourceInUs` unchanged.
  /// - Left neighbor's `durationUs` changes by `+deltaUs` (`timelineStartUs`
  ///   and `sourceInUs` remain unchanged).
  /// - Right neighbor's `timelineStartUs` changes by `+deltaUs`, `durationUs`
  ///   changes by `-deltaUs`, and `sourceInUs` shifts by `+deltaUs * speed`.
  /// - Total sequence duration and outer boundaries remain strictly constant.
  static ({
    List<TimelineClip> clips,
    bool canEdit,
    String? blockedReasonRu,
    String? blockedReasonEn,
    Set<String> involvedClipIds,
  }) computeSlideEditClips(
    VideoProject project, {
    required String clipId,
    int? timelineDeltaUs,
    int? newStartUs,
  }) {
    final target = project.clipById(clipId);
    if (target == null) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu: 'Клип не найден.',
        blockedReasonEn: 'Clip not found.',
        involvedClipIds: const <String>{},
      );
    }

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final centerGroup = resolveLinkedGroup(project, target);
    if (centerGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Slide Edit недоступен: дорожка клипа или связанной дорожки заблокирована.',
        blockedReasonEn:
            'Slide Edit unavailable: clip track or linked track is locked.',
        involvedClipIds: const <String>{},
      );
    }

    final fps = project.fps;
    final adjacencyToleranceUs = math.max(1000, fps.frameDurationUs);
    final minDurUs = math.max(80000, fps.frameDurationUs);

    // Resolve (leftNeighbor, centerMember, rightNeighbor) triplets for each
    // member in centerGroup.
    final triplets =
        <({TimelineClip left, TimelineClip center, TimelineClip right})>[];
    for (final m in centerGroup) {
      final trackClips = _clipsOnTrackSorted(project, m.trackId);
      final idx = trackClips.indexWhere((c) => c.id == m.id);
      if (idx <= 0 || idx >= trackClips.length - 1) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Slide Edit требует наличия соседних клипов слева и справа на той же дорожке.',
          blockedReasonEn:
              'Slide Edit requires both left and right adjacent clips on the same track.',
          involvedClipIds: const <String>{},
        );
      }
      final left = trackClips[idx - 1];
      final right = trackClips[idx + 1];
      final leftGap = (m.timelineStartUs - left.timelineEndUs).abs();
      final rightGap = (right.timelineStartUs - m.timelineEndUs).abs();
      if (leftGap > adjacencyToleranceUs || rightGap > adjacencyToleranceUs) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Slide Edit требует плотно прилегающих соседних клипов слева и справа без пустых промежутков.',
          blockedReasonEn:
              'Slide Edit requires contiguous left and right neighbor clips without gaps.',
          involvedClipIds: const <String>{},
        );
      }
      triplets.add((left: left, center: m, right: right));
    }

    // Also ensure that if left or right neighbors have linked partners on
    // locked tracks, we block to protect locked tracks & sync.
    for (final t in triplets) {
      final leftLinked = resolveLinkedGroup(project, t.left);
      final rightLinked = resolveLinkedGroup(project, t.right);
      if (leftLinked.any((c) => lockedTrackIds.contains(c.trackId)) ||
          rightLinked.any((c) => lockedTrackIds.contains(c.trackId))) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Slide Edit недоступен: связанная дорожка соседнего клипа заблокирована.',
          blockedReasonEn:
              'Slide Edit unavailable: a neighbor clip is linked to a locked track.',
          involvedClipIds: const <String>{},
        );
      }
    }

    final involvedIds = <String>{
      for (final t in triplets) ...[t.left.id, t.center.id, t.right.id],
    };

    final rawDeltaUs =
        timelineDeltaUs ?? ((newStartUs ?? target.timelineStartUs) - target.timelineStartUs);
    final sign = rawDeltaUs < 0 ? -1 : 1;
    var deltaUs = sign * fps.snapToFrameUs(rawDeltaUs.abs());

    // Compute valid [minDeltaUs, maxDeltaUs] across all triplets.
    var minDeltaUs = -(1 << 60);
    var maxDeltaUs = 1 << 60;

    for (final t in triplets) {
      final left = t.left;
      final right = t.right;

      // 1) Minimum duration constraints for left and right neighbors:
      //    left.durationUs + delta >= minDurUs  =>  delta >= minDurUs - left.durationUs
      //    right.durationUs - delta >= minDurUs =>  delta <= right.durationUs - minDurUs
      minDeltaUs = math.max(minDeltaUs, minDurUs - left.durationUs);
      maxDeltaUs = math.min(maxDeltaUs, right.durationUs - minDurUs);

      // 2) Left neighbor source limit when extending left neighbor (delta > 0):
      if (left.kind == ClipKind.video || left.kind == ClipKind.audio) {
        final maxLeftTimelineDur =
            ((left.maxSourceDurationUs - left.sourceInUs) / left.speed).floor();
        final maxExtendLeft = math.max(0, maxLeftTimelineDur - left.durationUs);
        maxDeltaUs = math.min(maxDeltaUs, maxExtendLeft);
      }

      // 3) Right neighbor source limit when extending right neighbor's head (delta < 0):
      if (right.kind == ClipKind.video || right.kind == ClipKind.audio) {
        final maxExtendRightHead = (right.sourceInUs / right.speed).floor();
        minDeltaUs = math.max(minDeltaUs, -maxExtendRightHead);

        final maxRightTotalTimeline =
            (right.maxSourceDurationUs / right.speed).floor();
        final minDeltaFromMaxSource =
            right.durationUs - maxRightTotalTimeline;
        if (maxRightTotalTimeline >= minDurUs) {
          minDeltaUs = math.max(minDeltaUs, minDeltaFromMaxSource);
        }
      }
    }

    if (minDeltaUs > maxDeltaUs) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
        involvedClipIds: involvedIds,
      );
    }

    deltaUs = deltaUs.clamp(minDeltaUs, maxDeltaUs);
    final sgn2 = deltaUs < 0 ? -1 : 1;
    deltaUs = sgn2 * fps.snapToFrameUs(deltaUs.abs());
    deltaUs = deltaUs.clamp(minDeltaUs, maxDeltaUs);

    if (deltaUs == 0) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
        involvedClipIds: involvedIds,
      );
    }

    final updatedById = <String, TimelineClip>{};
    for (final t in triplets) {
      final newLeftDur = t.left.durationUs + deltaUs;
      final newCenterStart = t.left.timelineStartUs + newLeftDur;
      final newRightStart = newCenterStart + t.center.durationUs;
      final newRightDur = t.right.durationUs - deltaUs;
      final newRightSrcIn =
          (t.right.kind == ClipKind.video || t.right.kind == ClipKind.audio)
              ? math.max(
                  0,
                  t.right.sourceInUs + (deltaUs * t.right.speed).round(),
                )
              : t.right.sourceInUs;

      updatedById[t.left.id] = t.left.copyWith(durationUs: newLeftDur);
      updatedById[t.center.id] =
          t.center.copyWith(timelineStartUs: newCenterStart);
      updatedById[t.right.id] = t.right.copyWith(
        timelineStartUs: newRightStart,
        durationUs: newRightDur,
        sourceInUs: newRightSrcIn,
      );
    }

    return (
      clips: project.clips
          .map((c) => updatedById[c.id] ?? c)
          .toList(growable: false),
      canEdit: true,
      blockedReasonRu: null,
      blockedReasonEn: null,
      involvedClipIds: involvedIds,
    );
  }

  /// Computes a frame-accurate Roll Edit on the shared boundary between two
  /// adjacent clips on the same track (and across any linked A/V partner
  /// tracks).
  ///
  /// The caller can specify either:
  /// - [leftClipId] (rolling the cut at `leftClip.timelineEndUs`), OR
  /// - [rightClipId] (rolling the cut at `rightClip.timelineStartUs`).
  /// And either [newBoundaryUs] or [timelineDeltaUs].
  static ({
    List<TimelineClip> clips,
    bool canEdit,
    String? blockedReasonRu,
    String? blockedReasonEn,
    Set<String> involvedClipIds,
    int? boundaryUs,
  }) computeRollEditClips(
    VideoProject project, {
    String? leftClipId,
    String? rightClipId,
    int? newBoundaryUs,
    int? timelineDeltaUs,
  }) {
    final fps = project.fps;
    final adjacencyToleranceUs = math.max(1000, fps.frameDurationUs);
    final minDurUs = math.max(80000, fps.frameDurationUs);

    TimelineClip? seedLeft =
        leftClipId != null ? project.clipById(leftClipId) : null;
    TimelineClip? seedRight =
        rightClipId != null ? project.clipById(rightClipId) : null;

    if (seedLeft != null && seedRight == null) {
      final trackClips = _clipsOnTrackSorted(project, seedLeft.trackId);
      final idx = trackClips.indexWhere((c) => c.id == seedLeft!.id);
      if (idx >= 0 && idx < trackClips.length - 1) {
        final cand = trackClips[idx + 1];
        if ((cand.timelineStartUs - seedLeft.timelineEndUs).abs() <=
            adjacencyToleranceUs) {
          seedRight = cand;
        }
      }
    } else if (seedRight != null && seedLeft == null) {
      final trackClips = _clipsOnTrackSorted(project, seedRight.trackId);
      final idx = trackClips.indexWhere((c) => c.id == seedRight!.id);
      if (idx > 0) {
        final cand = trackClips[idx - 1];
        if ((seedRight.timelineStartUs - cand.timelineEndUs).abs() <=
            adjacencyToleranceUs) {
          seedLeft = cand;
        }
      }
    }

    if (seedLeft == null || seedRight == null) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Roll Edit требует общей границы двух соседних клипов на одной дорожке.',
        blockedReasonEn:
            'Roll Edit requires a shared cut boundary between two adjacent clips on the same track.',
        involvedClipIds: const <String>{},
        boundaryUs: null,
      );
    }

    if (seedLeft.trackId != seedRight.trackId ||
        (seedRight.timelineStartUs - seedLeft.timelineEndUs).abs() >
            adjacencyToleranceUs) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Выбранные клипы не имеют общей границы на одной дорожке.',
        blockedReasonEn:
            'Selected clips do not share an adjacent boundary on the same track.',
        involvedClipIds: const <String>{},
        boundaryUs: null,
      );
    }

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final leftGroup = resolveLinkedGroup(project, seedLeft);
    final rightGroup = resolveLinkedGroup(project, seedRight);
    if (leftGroup.any((m) => lockedTrackIds.contains(m.trackId)) ||
        rightGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu:
            'Roll Edit недоступен: дорожка клипа или связанной дорожки заблокирована.',
        blockedReasonEn:
            'Roll Edit unavailable: clip track or linked track is locked.',
        involvedClipIds: const <String>{},
        boundaryUs: null,
      );
    }

    // Build synchronized (leftMember, rightMember) pairs across all tracks
    // represented in leftGroup / rightGroup.
    final pairs = <({TimelineClip left, TimelineClip right})>[];
    final pairedRightIds = <String>{};

    for (final lMember in leftGroup) {
      final trackClips = _clipsOnTrackSorted(project, lMember.trackId);
      final idx = trackClips.indexWhere((c) => c.id == lMember.id);
      if (idx < 0 || idx >= trackClips.length - 1) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Roll Edit недоступен: у связанного клипа отсутствует соседний клип на границе.',
          blockedReasonEn:
              'Roll Edit unavailable: linked clip has no adjacent partner at the cut boundary.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      final rCand = trackClips[idx + 1];
      if ((rCand.timelineStartUs - lMember.timelineEndUs).abs() >
          adjacencyToleranceUs) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Roll Edit недоступен: у связанного клипа отсутствует плотный стык.',
          blockedReasonEn:
              'Roll Edit unavailable: linked clip has no contiguous neighbor at the boundary.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      if (lockedTrackIds.contains(rCand.trackId)) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu: 'Roll Edit недоступен: дорожка заблокирована.',
          blockedReasonEn: 'Roll Edit unavailable: track is locked.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      pairs.add((left: lMember, right: rCand));
      pairedRightIds.add(rCand.id);
    }

    for (final rMember in rightGroup) {
      if (pairedRightIds.contains(rMember.id)) continue;
      final trackClips = _clipsOnTrackSorted(project, rMember.trackId);
      final idx = trackClips.indexWhere((c) => c.id == rMember.id);
      if (idx <= 0) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Roll Edit недоступен: у связанного правого клипа нет левого соседа.',
          blockedReasonEn:
              'Roll Edit unavailable: linked right clip has no left neighbor.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      final lCand = trackClips[idx - 1];
      if ((rMember.timelineStartUs - lCand.timelineEndUs).abs() >
          adjacencyToleranceUs) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu:
              'Roll Edit недоступен: у связанного правого клипа нет плотного стыка.',
          blockedReasonEn:
              'Roll Edit unavailable: linked right clip has no contiguous left neighbor.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      if (lockedTrackIds.contains(lCand.trackId)) {
        return (
          clips: project.clips,
          canEdit: false,
          blockedReasonRu: 'Roll Edit недоступен: дорожка заблокирована.',
          blockedReasonEn: 'Roll Edit unavailable: track is locked.',
          involvedClipIds: const <String>{},
          boundaryUs: null,
        );
      }
      pairs.add((left: lCand, right: rMember));
      pairedRightIds.add(rMember.id);
    }

    final involvedIds = <String>{
      for (final p in pairs) ...[p.left.id, p.right.id],
    };

    final oldBoundaryUs = seedLeft.timelineEndUs;
    final rawDeltaUs = timelineDeltaUs ??
        ((newBoundaryUs ?? oldBoundaryUs) - oldBoundaryUs);
    final sign = rawDeltaUs < 0 ? -1 : 1;
    var deltaUs = sign * fps.snapToFrameUs(rawDeltaUs.abs());

    var minDeltaUs = -(1 << 60);
    var maxDeltaUs = 1 << 60;

    for (final p in pairs) {
      final left = p.left;
      final right = p.right;

      // Minimum duration constraints
      minDeltaUs = math.max(minDeltaUs, minDurUs - left.durationUs);
      maxDeltaUs = math.min(maxDeltaUs, right.durationUs - minDurUs);

      // Left clip tail source handle limit (delta > 0)
      if (left.kind == ClipKind.video || left.kind == ClipKind.audio) {
        final maxLeftTimelineDur =
            ((left.maxSourceDurationUs - left.sourceInUs) / left.speed).floor();
        final maxExtendLeft = math.max(0, maxLeftTimelineDur - left.durationUs);
        maxDeltaUs = math.min(maxDeltaUs, maxExtendLeft);
      }

      // Right clip head source handle limit (delta < 0)
      if (right.kind == ClipKind.video || right.kind == ClipKind.audio) {
        final maxExtendRightHead = (right.sourceInUs / right.speed).floor();
        minDeltaUs = math.max(minDeltaUs, -maxExtendRightHead);

        final maxRightTotalTimeline =
            (right.maxSourceDurationUs / right.speed).floor();
        final minDeltaFromMaxSource =
            right.durationUs - maxRightTotalTimeline;
        if (maxRightTotalTimeline >= minDurUs) {
          minDeltaUs = math.max(minDeltaUs, minDeltaFromMaxSource);
        }
      }
    }

    if (minDeltaUs > maxDeltaUs) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
        involvedClipIds: involvedIds,
        boundaryUs: oldBoundaryUs,
      );
    }

    deltaUs = deltaUs.clamp(minDeltaUs, maxDeltaUs);
    final sgn2 = deltaUs < 0 ? -1 : 1;
    deltaUs = sgn2 * fps.snapToFrameUs(deltaUs.abs());
    deltaUs = deltaUs.clamp(minDeltaUs, maxDeltaUs);

    if (deltaUs == 0) {
      return (
        clips: project.clips,
        canEdit: true,
        blockedReasonRu: null,
        blockedReasonEn: null,
        involvedClipIds: involvedIds,
        boundaryUs: oldBoundaryUs,
      );
    }

    final updatedById = <String, TimelineClip>{};
    for (final p in pairs) {
      final newLeftDur = p.left.durationUs + deltaUs;
      final newRightStart = p.left.timelineStartUs + newLeftDur;
      final newRightDur = p.right.durationUs - deltaUs;
      final newRightSrcIn =
          (p.right.kind == ClipKind.video || p.right.kind == ClipKind.audio)
              ? math.max(
                  0,
                  p.right.sourceInUs + (deltaUs * p.right.speed).round(),
                )
              : p.right.sourceInUs;

      updatedById[p.left.id] = p.left.copyWith(durationUs: newLeftDur);
      updatedById[p.right.id] = p.right.copyWith(
        timelineStartUs: newRightStart,
        durationUs: newRightDur,
        sourceInUs: newRightSrcIn,
      );
    }

    return (
      clips: project.clips
          .map((c) => updatedById[c.id] ?? c)
          .toList(growable: false),
      canEdit: true,
      blockedReasonRu: null,
      blockedReasonEn: null,
      involvedClipIds: involvedIds,
      boundaryUs: oldBoundaryUs + deltaUs,
    );
  }

  /// Performs an independent trim (J-cut or L-cut) on [clipId] without
  /// modifying the boundaries of its linked A/V partner, while strictly
  /// preserving source media phase synchronization (`syncOriginTimelineUs`).
  ///
  /// - Video clips are snapped to exact video frame boundaries (`project.fps`).
  /// - Audio clips retain microsecond precision without forced video-frame
  ///   rounding.
  /// - If [rollAdjacentOnSameTrack] is true and extending the head/tail touches
  ///   a contiguous neighbor on the same track, the neighbor's opposite edge
  ///   is trimmed so no illegal overlap is created. Otherwise the extension is
  ///   clamped to the neighbor's boundary.
  /// - Ensures the linked group has a shared `linkedGroupId` so the link
  ///   persists cleanly in `.vxproj`.
  static ({
    List<TimelineClip> clips,
    bool canEdit,
    String? blockedReasonRu,
    String? blockedReasonEn,
  }) computeIndependentAvTrimClips(
    VideoProject project, {
    required String clipId,
    required int newStartUs,
    required int newDurationUs,
    bool isHeadTrim = false,
    bool rollAdjacentOnSameTrack = true,
    String? assignGroupIdIfImplicit,
  }) {
    final target = project.clipById(clipId);
    if (target == null) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu: 'Клип не найден.',
        blockedReasonEn: 'Clip not found.',
      );
    }

    final lockedTrackIds = project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    if (lockedTrackIds.contains(target.trackId)) {
      return (
        clips: project.clips,
        canEdit: false,
        blockedReasonRu: 'Дорожка клипа заблокирована.',
        blockedReasonEn: 'Clip track is locked.',
      );
    }

    final fps = project.fps;
    final isVideo = target.kind == ClipKind.video;
    final minDurUs = isVideo ? math.max(80000, fps.frameDurationUs) : 40000;
    final adjacencyToleranceUs = math.max(1000, fps.frameDurationUs);

    final trackClips = _clipsOnTrackSorted(project, target.trackId);
    final idx = trackClips.indexWhere((c) => c.id == target.id);
    final prevOnTrack = idx > 0 ? trackClips[idx - 1] : null;
    final nextOnTrack =
        (idx >= 0 && idx < trackClips.length - 1) ? trackClips[idx + 1] : null;

    final effectiveHead = isHeadTrim || newStartUs != target.timelineStartUs;
    final updatedById = <String, TimelineClip>{};

    // Preserve explicit link across J/L cuts if the pair was previously
    // implicitly linked.
    final linkedGroup = resolveLinkedGroup(project, target);
    if (linkedGroup.length > 1 &&
        (target.linkedGroupId == null || target.linkedGroupId!.isEmpty) &&
        assignGroupIdIfImplicit != null &&
        assignGroupIdIfImplicit.isNotEmpty) {
      for (final m in linkedGroup) {
        updatedById[m.id] = m.copyWith(linkedGroupId: assignGroupIdIfImplicit);
      }
    }

    final currentTarget = updatedById[target.id] ?? target;

    if (effectiveHead) {
      // Head trim (e.g. J-cut when target is audio and newStartUs < oldStartUs,
      // or video head trim when target is video).
      final oldEndUs = currentTarget.timelineEndUs;
      var candStartUs = newStartUs < 0 ? 0 : newStartUs;
      if (isVideo) {
        candStartUs = fps.snapToFrameUs(candStartUs);
      }
      if (oldEndUs - candStartUs < minDurUs) {
        candStartUs = math.max(0, oldEndUs - minDurUs);
        if (isVideo) candStartUs = fps.snapToFrameUs(candStartUs);
      }

      // Source media lower bound (sourceInUs >= 0) and upper bound
      if (currentTarget.kind == ClipKind.video ||
          currentTarget.kind == ClipKind.audio) {
        final minStartFromSourceZero = currentTarget.timelineStartUs -
            (currentTarget.sourceInUs / currentTarget.speed).floor();
        if (candStartUs < minStartFromSourceZero) {
          candStartUs = isVideo
              ? fps.snapToFrameUs(math.max(0, minStartFromSourceZero))
              : math.max(0, minStartFromSourceZero);
        }
        final maxDurFromSource =
            (currentTarget.maxSourceDurationUs / currentTarget.speed).floor();
        final minStartFromMaxSource = oldEndUs - maxDurFromSource;
        if (maxDurFromSource >= minDurUs &&
            candStartUs < minStartFromMaxSource) {
          candStartUs = isVideo
              ? fps.snapToFrameUs(math.max(0, minStartFromMaxSource))
              : math.max(0, minStartFromMaxSource);
        }
      }

      // Check preceding neighbor on the same track to prevent overlaps.
      if (prevOnTrack != null && candStartUs < prevOnTrack.timelineEndUs) {
        final isContiguous =
            (currentTarget.timelineStartUs - prevOnTrack.timelineEndUs).abs() <=
                adjacencyToleranceUs;
        if (rollAdjacentOnSameTrack && isContiguous) {
          final prevMinDur = prevOnTrack.kind == ClipKind.video
              ? math.max(80000, fps.frameDurationUs)
              : 40000;
          final minAllowedBoundary = prevOnTrack.timelineStartUs + prevMinDur;
          if (candStartUs < minAllowedBoundary) {
            candStartUs = isVideo
                ? fps.snapToFrameUs(minAllowedBoundary)
                : minAllowedBoundary;
          }
          final newPrevDur = candStartUs - prevOnTrack.timelineStartUs;
          if (newPrevDur != prevOnTrack.durationUs &&
              newPrevDur >= prevMinDur) {
            final basePrev = updatedById[prevOnTrack.id] ?? prevOnTrack;
            updatedById[prevOnTrack.id] =
                basePrev.copyWith(durationUs: newPrevDur);
          }
        } else {
          candStartUs = prevOnTrack.timelineEndUs;
        }
      }

      final deltaStartUs = candStartUs - currentTarget.timelineStartUs;
      final nextDurUs = oldEndUs - candStartUs;
      final nextSrcInUs = (currentTarget.kind == ClipKind.video ||
              currentTarget.kind == ClipKind.audio)
          ? math.max(
              0,
              currentTarget.sourceInUs +
                  (deltaStartUs * currentTarget.speed).round(),
            )
          : currentTarget.sourceInUs;

      updatedById[currentTarget.id] = currentTarget.copyWith(
        timelineStartUs: candStartUs,
        durationUs: nextDurUs,
        sourceInUs: nextSrcInUs,
      );
    } else {
      // Tail trim (e.g. L-cut when target is audio and newDurationUs > oldDurationUs,
      // or video tail trim when target is video).
      var candDurUs = math.max(minDurUs, newDurationUs);
      if (isVideo) {
        candDurUs = math.max(minDurUs, fps.snapToFrameUs(candDurUs));
      }

      if (currentTarget.kind == ClipKind.video ||
          currentTarget.kind == ClipKind.audio) {
        final maxTimelineFromSource = ((currentTarget.maxSourceDurationUs -
                    currentTarget.sourceInUs) /
                currentTarget.speed)
            .floor();
        if (maxTimelineFromSource >= minDurUs &&
            candDurUs > maxTimelineFromSource) {
          candDurUs = isVideo
              ? math.max(minDurUs, fps.snapToFrameUs(maxTimelineFromSource))
              : maxTimelineFromSource;
        }
      }

      var candEndUs = currentTarget.timelineStartUs + candDurUs;
      if (nextOnTrack != null && candEndUs > nextOnTrack.timelineStartUs) {
        final isContiguous =
            (nextOnTrack.timelineStartUs - currentTarget.timelineEndUs).abs() <=
                adjacencyToleranceUs;
        if (rollAdjacentOnSameTrack && isContiguous) {
          final nextMinDur = nextOnTrack.kind == ClipKind.video
              ? math.max(80000, fps.frameDurationUs)
              : 40000;
          final maxAllowedBoundary = nextOnTrack.timelineEndUs - nextMinDur;
          if (candEndUs > maxAllowedBoundary) {
            candEndUs = isVideo
                ? fps.snapToFrameUs(maxAllowedBoundary)
                : maxAllowedBoundary;
          }
          candDurUs = candEndUs - currentTarget.timelineStartUs;
          final nextShiftUs = candEndUs - nextOnTrack.timelineStartUs;
          final newNextDur = nextOnTrack.timelineEndUs - candEndUs;
          if (nextShiftUs != 0 && newNextDur >= nextMinDur) {
            final baseNext = updatedById[nextOnTrack.id] ?? nextOnTrack;
            final newNextSrcIn = (baseNext.kind == ClipKind.video ||
                    baseNext.kind == ClipKind.audio)
                ? math.max(
                    0,
                    baseNext.sourceInUs +
                        (nextShiftUs * baseNext.speed).round(),
                  )
                : baseNext.sourceInUs;
            updatedById[nextOnTrack.id] = baseNext.copyWith(
              timelineStartUs: candEndUs,
              durationUs: newNextDur,
              sourceInUs: newNextSrcIn,
            );
          }
        } else {
          candEndUs = nextOnTrack.timelineStartUs;
          candDurUs = math.max(minDurUs, candEndUs - currentTarget.timelineStartUs);
        }
      }

      updatedById[currentTarget.id] = currentTarget.copyWith(
        durationUs: candDurUs,
      );
    }

    return (
      clips: project.clips
          .map((c) => updatedById[c.id] ?? c)
          .toList(growable: false),
      canEdit: true,
      blockedReasonRu: null,
      blockedReasonEn: null,
    );
  }
}

class JLCutCommand implements EditorCommand {
  JLCutCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'J/L cut';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}

class RippleDeleteCommand implements EditorCommand {
  RippleDeleteCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'Ripple delete';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}

class RippleTrimCommand implements EditorCommand {
  RippleTrimCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'Ripple trim';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}

class SlipEditCommand implements EditorCommand {
  SlipEditCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'Slip edit';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}

class SlideEditCommand implements EditorCommand {
  SlideEditCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'Slide edit';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}

class RollEditCommand implements EditorCommand {
  RollEditCommand({
    required this.beforeClips,
    required this.afterClips,
    String? label,
  }) : _label = label ?? 'Roll edit';

  final List<TimelineClip> beforeClips;
  final List<TimelineClip> afterClips;
  final String _label;

  @override
  String get label => _label;

  @override
  VideoProject execute(VideoProject project) =>
      project.copyWith(clips: afterClips);

  @override
  VideoProject undo(VideoProject project) =>
      project.copyWith(clips: beforeClips);
}
