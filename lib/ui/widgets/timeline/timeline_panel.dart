import 'dart:io';
import 'dart:math' as math;
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/commands/editor_command.dart';
import '../../../domain/models/clip.dart';
import '../../../domain/models/effects.dart';
import '../../../domain/models/media_asset.dart';
import '../../../domain/models/project.dart';
import '../../../domain/models/track.dart';
import '../../../native/window_drop_service.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/vexumi_menu_item.dart';
import '../dialogs/vertical_video_studio.dart';
import 'graph_editor_panel.dart';
import 'timeline_auto_scroll.dart';

/// Consistent selection blue across Dark, Light and OLED themes. It is
/// intentionally brighter than the video-clip colour so the outline stays
/// visible on blue clips as well.
const Color _kSelectionBlue = Color(0xFF3B82F6);

@immutable
class _ClipDragPreview {
  const _ClipDragPreview({
    required this.startUs,
    required this.trackId,
    required this.trackDelta,
    this.durationUs,
    this.sourceInUs,
  });

  final int startUs;
  final String trackId;
  final int trackDelta;
  final int? durationUs;
  final int? sourceInUs;
}

class TimelinePanel extends ConsumerStatefulWidget {
  const TimelinePanel({super.key, required this.isCompact});

  final bool isCompact;

  @override
  ConsumerState<TimelinePanel> createState() => _TimelinePanelState();
}

class _TimelinePanelState extends ConsumerState<TimelinePanel>
    with SingleTickerProviderStateMixin {
  static const double _trackHeight = 58.0;
  void _retainVerticalWheel(PointerSignalEvent signal) {
    if (signal is PointerScrollEvent &&
        signal.scrollDelta.dy.abs() > signal.scrollDelta.dx.abs()) {
      GestureBinding.instance.pointerSignalResolver.register(signal, (event) {
        (event as PointerScrollEvent).respond(allowPlatformDefault: false);
      });
    }
  }

  void _zoomRuler(PointerSignalEvent signal, double renderedZoom) {
    if (signal is! PointerScrollEvent ||
        signal.scrollDelta.dy.abs() <= signal.scrollDelta.dx.abs()) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(signal, (event) {
      if (!_hScroll.hasClients) return;
      final cursorInContent = signal.localPosition.dx;
      final cursorInViewport = cursorInContent - _hScroll.offset;
      final notifier = ref.read(playbackProvider.notifier);
      final currentZoom = ref.read(playbackProvider).zoomPxPerSec;
      final factor = signal.scrollDelta.dy < 0 ? 1.12 : 1 / 1.12;
      notifier.setZoom(currentZoom * factor);
      final nextZoom = ref.read(playbackProvider).zoomPxPerSec;
      final anchoredOffset =
          cursorInContent * nextZoom / renderedZoom - cursorInViewport;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_hScroll.hasClients ||
            ref.read(playbackProvider).zoomPxPerSec != nextZoom) {
          return;
        }
        final position = _hScroll.position;
        _hScroll.jumpTo(anchoredOffset.clamp(
            position.minScrollExtent, position.maxScrollExtent));
      });
      (event as PointerScrollEvent).respond(allowPlatformDefault: false);
    });
  }

  static const double _rulerHeight = 32.0;

  final GlobalKey _lanesViewportKey = GlobalKey();
  final ScrollController _hScroll = ScrollController();
  final ScrollController _vScrollHeaders = ScrollController();
  final ScrollController _vScrollLanes = ScrollController();
  bool _syncingVScroll = false;

  // Single ticker for manual playhead drag edge auto-scrolling.
  late final Ticker _autoScrollTicker;
  bool _isScrubbingPlayhead = false;
  double? _scrubPointerGlobalX;
  Duration _lastAutoScrollElapsed = Duration.zero;
  ValueNotifier<int>? _attachedPlayheadNotifier;
  int _maxTimelineUs = 60000000;
  double _totalContentWidth = 1200.0;

  // O(1) lookup caches rebuilt only when project.clips / assets / fps change.
  List<TimelineClip>? _cachedClips;
  List<MediaAsset>? _cachedAssets;
  FrameRate? _cachedFps;
  Map<String, MediaAsset> _assetsById = const {};
  Map<String, List<TimelineClip>> _clipsByTrackId = const {};
  Map<String, List<TimelineClip>> _clipGroupByGroupId = const {};
  final Map<String, List<TimelineClip>> _linkedGroupCache = {};

  void _ensureProjectLookups(VideoProject project) {
    if (!identical(project.assets, _cachedAssets)) {
      _cachedAssets = project.assets;
      _assetsById = {for (final a in project.assets) a.id: a};
    }
    if (!identical(project.clips, _cachedClips) || project.fps != _cachedFps) {
      _cachedClips = project.clips;
      _cachedFps = project.fps;
      final byTrack = <String, List<TimelineClip>>{};
      final byGroup = <String, List<TimelineClip>>{};
      for (final cl in project.clips) {
        (byTrack[cl.trackId] ??= <TimelineClip>[]).add(cl);
        final gid = cl.groupId;
        if (gid != null && gid.isNotEmpty) {
          (byGroup[gid] ??= <TimelineClip>[]).add(cl);
        }
      }
      _clipsByTrackId = byTrack;
      _clipGroupByGroupId = byGroup;
      _linkedGroupCache.clear();
    }
  }

  List<TimelineClip> _resolveLinkedGroupCached(
    VideoProject project,
    TimelineClip clip,
  ) {
    return _linkedGroupCache.putIfAbsent(
      clip.id,
      () => RippleEditRules.resolveLinkedGroup(project, clip),
    );
  }

  String? _draggingClipId;
  int? _dragPreviewStartUs;
  int? _dragPreviewDurationUs;
  String? _dragPreviewTrackId;
  int? _activeSnapLineUs;
  bool _rippleTrimMode = false;

  /// «Graphs» mode (graph editor) instead of the track lanes.
  bool _graphMode = false;

  /// Horizontal scroll of the graph editor. A separate controller (one
  /// scroll view each): the old mode's scroll view detaches only after
  /// layout, so sharing [_hScroll] would attach two views for a frame.
  ScrollController? _graphScroll;

  /// Switches between the lanes and the graph editor, carrying the
  /// horizontal scroll position over.
  void _setGraphMode(bool value) {
    if (value == _graphMode) return;
    if (value) {
      final offset = _hScroll.hasClients ? _hScroll.offset : 0.0;
      _graphScroll?.dispose();
      _graphScroll = ScrollController(initialScrollOffset: offset);
      setState(() => _graphMode = true);
      return;
    }
    final old = _graphScroll;
    final offset =
        old != null && old.hasClients ? old.positions.last.pixels : 0.0;
    setState(() => _graphMode = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_graphScroll == old) _graphScroll = null;
      old?.dispose();
      if (!mounted || !_hScroll.hasClients) return;
      _hScroll.jumpTo(offset.clamp(0.0, _hScroll.position.maxScrollExtent));
    });
  }
  bool _independentAvTrimMode = false;
  bool _activeTrimIsHead = false;
  bool _activeTrimIsRipple = false;
  bool _activeTrimIsIndependentAv = false;
  int _activeToolDeltaUs = 0;
  Map<String, _ClipDragPreview> _dragPreviewByClip = const {};
  Map<String, ({int startUs, String trackId})> _dragGroupOrigin = const {};
  final FocusNode _timelineFocusNode = FocusNode(debugLabel: 'timeline');

  String? _mediaHoverTrackId;
  int? _mediaHoverStartUs;
  int? _mediaHoverDurationUs;

  Offset? _marqueeStartContentPos;
  Offset? _marqueeCurrentContentPos;
  bool _marqueeAdditive = false;
  Set<String> _marqueeBaseSelection = const <String>{};

  @override
  void initState() {
    super.initState();
    _autoScrollTicker = createTicker(_onAutoScrollTick);
    _attachedPlayheadNotifier = ref.read(playbackProvider.notifier).playheadUs;
    _attachedPlayheadNotifier?.addListener(_onPlayheadChangedForPlaybackFollow);
    _vScrollHeaders.addListener(() {
      if (_syncingVScroll || !_vScrollLanes.hasClients) return;
      _syncingVScroll = true;
      _vScrollLanes.jumpTo(_vScrollHeaders.offset);
      _syncingVScroll = false;
    });
    _vScrollLanes.addListener(() {
      if (_syncingVScroll || !_vScrollHeaders.hasClients) return;
      _syncingVScroll = true;
      _vScrollHeaders.jumpTo(_vScrollLanes.offset);
      _syncingVScroll = false;
    });
  }

  @override
  void dispose() {
    _attachedPlayheadNotifier
        ?.removeListener(_onPlayheadChangedForPlaybackFollow);
    _autoScrollTicker.dispose();
    _hScroll.dispose();
    _graphScroll?.dispose();
    _vScrollHeaders.dispose();
    _vScrollLanes.dispose();
    _timelineFocusNode.dispose();
    super.dispose();
  }

  List<String> _orderedClipIds() {
    final project = ref.read(projectProvider).project;
    final tracks = project.tracks;
    final unlockedTrackIds =
        tracks.where((t) => !t.locked).map((t) => t.id).toSet();
    final order = {for (final t in tracks) t.id: t.order};
    final clips = project.clips
        .where((c) => unlockedTrackIds.contains(c.trackId))
        .toList();
    clips.sort((a, b) {
      final cmp = (order[a.trackId] ?? 0).compareTo(order[b.trackId] ?? 0);
      if (cmp != 0) return cmp;
      final startCmp = a.timelineStartUs.compareTo(b.timelineStartUs);
      return startCmp != 0 ? startCmp : a.id.compareTo(b.id);
    });
    return clips.map((c) => c.id).toList();
  }

  void _activateClip(String clipId, {bool forDrag = false}) {
    final project = ref.read(projectProvider).project;
    final clip = project.clipById(clipId);
    if (clip != null) {
      final track =
          project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
      if (track?.locked ?? false) return;
    }
    final playback = ref.read(playbackProvider.notifier);
    final current = ref.read(playbackProvider).selectedClipIds;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    if (forDrag) {
      if (shift) {
        playback.selectClipRange(clipId, _orderedClipIds());
      } else if (ctrl) {
        if (!current.contains(clipId)) {
          playback.toggleClipSelection(clipId);
        }
      } else if (!current.contains(clipId)) {
        playback.selectClip(clipId);
      }
      return;
    }
    if (shift) {
      playback.selectClipRange(clipId, _orderedClipIds());
    } else if (ctrl) {
      playback.toggleClipSelection(clipId);
    } else {
      playback.selectClip(clipId);
    }
  }

  Offset? _globalToLaneContentOffset(Offset globalPos) {
    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final local = box.globalToLocal(globalPos);
    final scrollX = _hScroll.hasClients ? _hScroll.offset : 0.0;
    final scrollY = _vScrollLanes.hasClients ? _vScrollLanes.offset : 0.0;
    final contentX = math.max(0.0, scrollX + local.dx);
    final laneY = math.max(0.0, local.dy - _rulerHeight + scrollY);
    return Offset(contentX, laneY);
  }

  void _beginMarqueeSelection(Offset globalPos) {
    final contentPos = _globalToLaneContentOffset(globalPos);
    if (contentPos == null) return;
    final additive = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isShiftPressed;
    setState(() {
      _marqueeStartContentPos = contentPos;
      _marqueeCurrentContentPos = contentPos;
      _marqueeAdditive = additive;
      _marqueeBaseSelection = additive
          ? Set<String>.from(ref.read(playbackProvider).selectedClipIds)
          : const <String>{};
    });
  }

  void _updateMarqueeSelection(Offset globalPos) {
    if (_marqueeStartContentPos == null) return;
    final contentPos = _globalToLaneContentOffset(globalPos);
    if (contentPos == null) return;
    setState(() {
      _marqueeCurrentContentPos = contentPos;
    });
    final rect = Rect.fromPoints(_marqueeStartContentPos!, contentPos);
    if (rect.width < 3.0 && rect.height < 3.0) return;
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final tracks = ref.read(projectProvider).project.tracks;
    if (tracks.isEmpty) return;
    final startUs = _pxToUs(math.max(0.0, rect.left), pxPerSec);
    final endUs = _pxToUs(math.max(0.0, rect.right), pxPerSec);
    final minIdx =
        (rect.top / _trackHeight).floor().clamp(0, tracks.length - 1);
    final maxIdx =
        (rect.bottom / _trackHeight).floor().clamp(0, tracks.length - 1);
    final hitTracks = <String>{
      for (var i = minIdx; i <= maxIdx; i++) tracks[i].id,
    };
    ref.read(projectProvider.notifier).selectClipsInRect(
          startUs: startUs,
          endUs: endUs,
          trackIds: hitTracks,
          additive: _marqueeAdditive,
          baseSelection: _marqueeBaseSelection,
        );
  }

  void _endMarqueeSelection() {
    if (_marqueeStartContentPos == null && _marqueeCurrentContentPos == null) {
      return;
    }
    setState(() {
      _marqueeStartContentPos = null;
      _marqueeCurrentContentPos = null;
      _marqueeAdditive = false;
      _marqueeBaseSelection = const <String>{};
    });
  }

  TimelineMarker? _markerNearGlobalX(double globalX, {double tolerancePx = 10.0}) {
    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final localX = box.globalToLocal(Offset(globalX, 0)).dx;
    final scrollX = _hScroll.hasClients ? _hScroll.offset : 0.0;
    final contentX = scrollX + localX;
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final markers = ref.read(projectProvider).project.markers;
    TimelineMarker? best;
    var bestDist = tolerancePx + 0.01;
    for (final m in markers) {
      final mx = _usToPx(m.positionUs, pxPerSec);
      final d = (mx - contentX).abs();
      if (d <= tolerancePx && d < bestDist) {
        bestDist = d;
        best = m;
      }
    }
    return best;
  }

  Future<void> _promptRenameMarkerDialog(TimelineMarker marker) async {
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final controller = TextEditingController(text: marker.label);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isRu ? 'Переименовать маркер' : 'Rename Marker'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            labelText: isRu ? 'Название маркера' : 'Marker label',
            hintText: isRu ? 'Например: Припев / Склейка' : 'e.g. Chorus / Cut',
          ),
          onSubmitted: (val) => Navigator.of(ctx).pop(val),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(isRu ? 'Отмена' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: Text(isRu ? 'Сохранить' : 'Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (newName == null || !mounted) return;
    ref.read(projectProvider.notifier).renameMarker(marker.id, newName);
  }

  Future<void> _showRulerContextMenu(Offset globalPos) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final scrollX = _hScroll.hasClients ? _hScroll.offset : 0.0;
    final localX = box.globalToLocal(globalPos).dx;
    final clickTimeUs =
        _pxToUs(math.max(0.0, scrollX + localX), pxPerSec);
    final hitMarker = _markerNearGlobalX(globalPos.dx, tolerancePx: 11.0);
    final hasMarkers = ref.read(projectProvider).project.markers.isNotEmpty;

    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPos & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        buildVexumiPopupMenuItem(
          value: 'add_at_playhead',
          icon: FluentIcons.flag_20_regular,
          label: isRu
              ? 'Добавить маркер на плейхеде'
              : 'Add Marker at Playhead',
          shortcut: 'M',
        ),
        buildVexumiPopupMenuItem(
          value: 'add_here',
          icon: FluentIcons.add_20_regular,
          label: isRu ? 'Добавить маркер здесь' : 'Add Marker Here',
        ),
        if (hitMarker != null) ...[
          const PopupMenuDivider(),
          buildVexumiPopupMenuItem(
            value: 'seek_marker',
            icon: FluentIcons.arrow_right_20_regular,
            label: isRu
                ? 'Перейти к маркеру${hitMarker.label.isNotEmpty ? " «${hitMarker.label}»" : ""}'
                : 'Go to Marker${hitMarker.label.isNotEmpty ? " \"${hitMarker.label}\"" : ""}',
          ),
          buildVexumiPopupMenuItem(
            value: 'rename_marker',
            icon: FluentIcons.edit_20_regular,
            label: isRu ? 'Переименовать маркер…' : 'Rename Marker…',
          ),
          buildVexumiPopupMenuItem(
            value: 'delete_marker',
            icon: FluentIcons.delete_20_regular,
            label: isRu ? 'Удалить маркер' : 'Delete Marker',
            isDanger: true,
          ),
        ],
        const PopupMenuDivider(),
        buildVexumiPopupMenuItem(
          value: 'prev_marker',
          icon: FluentIcons.chevron_left_20_regular,
          label: isRu ? 'Предыдущий маркер' : 'Previous Marker',
          shortcut: '[',
          enabled: hasMarkers,
        ),
        buildVexumiPopupMenuItem(
          value: 'next_marker',
          icon: FluentIcons.chevron_right_20_regular,
          label: isRu ? 'Следующий маркер' : 'Next Marker',
          shortcut: ']',
          enabled: hasMarkers,
        ),
      ],
    );
    if (!mounted) return;
    final projNotifier = ref.read(projectProvider.notifier);
    switch (selected) {
      case 'add_at_playhead':
        projNotifier.addMarker();
      case 'add_here':
        projNotifier.addMarker(positionUs: clickTimeUs);
      case 'seek_marker':
        if (hitMarker != null) {
          ref.read(playbackProvider.notifier).seekUs(hitMarker.positionUs);
        }
      case 'rename_marker':
        if (hitMarker != null) {
          await _promptRenameMarkerDialog(hitMarker);
        }
      case 'delete_marker':
        if (hitMarker != null) {
          projNotifier.removeMarker(hitMarker.id);
        }
      case 'prev_marker':
        projNotifier.seekToPreviousMarker();
      case 'next_marker':
        projNotifier.seekToNextMarker();
    }
  }

  void _activateTrack(String trackId) {
    final playback = ref.read(playbackProvider.notifier);
    final ordered = ref
        .read(projectProvider)
        .project
        .tracks
        .map((t) => t.id)
        .toList();
    if (HardwareKeyboard.instance.isShiftPressed) {
      playback.selectTrackRange(trackId, ordered);
    } else if (HardwareKeyboard.instance.isControlPressed) {
      playback.toggleTrackSelection(trackId);
    } else {
      playback.selectTrack(trackId);
    }
  }

  Future<void> _confirmDeleteTracks(Set<String> trackIds) async {
    final project = ref.read(projectProvider).project;
    final tracks = project.tracks.where((t) => trackIds.contains(t.id)).toList();
    if (tracks.isEmpty) return;
    final hasClips = project.clips.any((c) => trackIds.contains(c.trackId));
    if (hasClips) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(isRu ? 'Удалить дорожки?' : 'Delete tracks?'),
          content: Text(
            isRu
                ? 'Выбранные дорожки содержат клипы. Они будут удалены вместе с дорожками (одна отмена вернёт всё обратно).'
                : 'The selected tracks contain clips. They will be removed together with the tracks (a single Undo restores everything).',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(isRu ? 'Отмена' : 'Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: VexumiColors.of(ctx).danger,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(isRu ? 'Удалить' : 'Delete'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    ref.read(projectProvider.notifier).deleteTracks(trackIds);
  }

  double _usToPx(int us, double pxPerSec) => (us / 1000000.0) * pxPerSec;

  int _pxToUs(double px, double pxPerSec) =>
      ((px / pxPerSec) * 1000000.0).round();

  /// Resolves a global screen position inside the timeline lanes area to
  /// `(trackId, timelineStartUs)`. Returns null if outside the timeline panel.
  (String?, int)? resolveGlobalDropTarget(Offset globalPos) {
    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final local = box.globalToLocal(globalPos);
    if (local.dx < 0 ||
        local.dy < 0 ||
        local.dx > box.size.width ||
        local.dy > box.size.height) {
      return null;
    }
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final scrollX = _hScroll.hasClients ? _hScroll.offset : 0.0;
    final scrollY = _vScrollLanes.hasClients ? _vScrollLanes.offset : 0.0;
    final rawUs = _pxToUs(math.max(0.0, scrollX + local.dx), pxPerSec);
    final snappedUs = ref.read(projectProvider.notifier).snapCandidateUs(rawUs);

    final tracks = ref.read(projectProvider).project.tracks;
    String? targetTrackId;
    final laneY = local.dy - _rulerHeight + scrollY;
    if (laneY >= 0 && tracks.isNotEmpty) {
      final idx = (laneY ~/ _trackHeight).clamp(0, tracks.length - 1);
      targetTrackId = tracks[idx].id;
    }
    return (targetTrackId, snappedUs);
  }

  /// Takes the keyboard focus for timeline shortcuts. Focus inside the graph
  /// editor stays, so that a toolbar click does not end keyboard editing; a
  /// text field there is still left, which commits its value.
  void _takeFocusOnPointerDown() {
    final focused = FocusManager.instance.primaryFocus?.context;
    final inGraph =
        focused?.findAncestorWidgetOfExactType<GraphEditorPanel>() != null;
    final typing =
        focused?.findAncestorWidgetOfExactType<EditableText>() != null;
    if (!inGraph || typing) _timelineFocusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final projState = ref.watch(projectProvider.select(
        ref.read(projectProvider.notifier).settledState));
    final project = projState.project;
    final selectedClipIds =
        ref.watch(playbackProvider.select((st) => st.selectedClipIds));
    final selectedTrackIds =
        ref.watch(playbackProvider.select((st) => st.selectedTrackIds));
    final pxPerSec =
        ref.watch(playbackProvider.select((st) => st.zoomPxPerSec));
    final editTool = ref.watch(playbackProvider.select((st) => st.editTool));
    final playbackNotifier = ref.read(playbackProvider.notifier);
    final projNotifier = ref.read(projectProvider.notifier);
    final lang = ref.watch(settingsProvider.select((st) => st.language));
    final followPlayhead =
        ref.watch(settingsProvider.select((st) => st.followPlayhead));
    final snapEnabled =
        ref.watch(settingsProvider.select((st) => st.snapEnabled));
    final s = AppStrings(lang);
    final windowDrop = ref.watch(windowDropProvider);
    _ensureProjectLookups(project);

    final headerWidth = widget.isCompact ? 112.0 : 172.0;

    final maxEndUs = math.max(project.totalDurationUs + 15000000, 60000000);
    final contentWidth = math.max(1200.0, _usToPx(maxEndUs, pxPerSec));
    _maxTimelineUs = maxEndUs;

    bool isExternalHoveringTimeline = false;
    if (windowDrop.isDragging) {
      final box = context.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize) {
        final local = box.globalToLocal(windowDrop.position);
        isExternalHoveringTimeline = local.dx >= 0 &&
            local.dy >= 0 &&
            local.dx <= box.size.width &&
            local.dy <= box.size.height;
      }
    }

    return Focus(
      focusNode: _timelineFocusNode,
      onFocusChange: playbackNotifier.setTimelineFocused,
      child: Listener(
        onPointerDown: (_) => _takeFocusOnPointerDown(),
        child: _ThemedTimelineSurface(
      child: Stack(
        children: [
          Column(
            children: [
              _TimelineToolbar(
                strings: s,
                hasSelection: selectedClipIds.isNotEmpty,
                canGroupSelection: selectedClipIds.length >= 2,
                hasGroupedInSelection: project.clips.any((c) =>
                    selectedClipIds.contains(c.id) &&
                    c.groupId != null &&
                    c.groupId!.isNotEmpty),
                hasMarkers: project.markers.isNotEmpty,
                zoomPxPerSec: pxPerSec,
                followPlayhead: followPlayhead,
                snapEnabled: snapEnabled,
                rippleTrimMode: _rippleTrimMode,
                editTool: editTool,
                onSelectEditTool: playbackNotifier.setEditTool,
                onSplit: () => projNotifier.splitClipAtPlayhead(),
                onDuplicate: projNotifier.duplicateSelectedClip,
                onDelete: projNotifier.deleteSelectedClip,
                onRippleDelete: projNotifier.rippleDeleteSelectedClip,
                onGroupSelected: projNotifier.groupSelectedClips,
                onUngroupSelected: projNotifier.ungroupSelectedClips,
                onAddMarker: () => projNotifier.addMarker(),
                onPrevMarker: () => projNotifier.seekToPreviousMarker(),
                onNextMarker: () => projNotifier.seekToNextMarker(),
                onAddVideoTrack: () => projNotifier.addTrack(TrackKind.video),
                onAddAudioTrack: () => projNotifier.addTrack(TrackKind.audio),
                onAddTextClip: () => projNotifier.addTextClip(),
                onToggleFollowPlayhead: () => ref
                    .read(settingsProvider.notifier)
                    .toggleFollowPlayhead(),
                onToggleSnap: () =>
                    ref.read(settingsProvider.notifier).toggleSnap(),
                onToggleRippleTrim: () =>
                    setState(() => _rippleTrimMode = !_rippleTrimMode),
                onZoomChanged: playbackNotifier.setZoom,
              ),
              if (_graphMode)
                Expanded(
                  child: LayoutBuilder(builder: (ctx, cons) {
                    _totalContentWidth = math.max(
                        cons.maxWidth - headerWidth, contentWidth);
                    return GraphEditorPanel(
                      horizontalController: _graphScroll!,
                      contentWidth: _totalContentWidth,
                      headerWidth: headerWidth,
                      rulerHeight: _rulerHeight,
                      compact: widget.isCompact,
                      modeSwitch: TimelineModeSwitch(
                        graphMode: true,
                        onChanged: _setGraphMode,
                        isRu: s.isRu,
                        compact: widget.isCompact,
                      ),
                    );
                  }),
                )
              else
              Expanded(
                child: Row(
                  children: [
                    SizedBox(
                      width: headerWidth,
                      child: Column(
                        children: [
                          Builder(
                            builder: (ctx) {
                              final c = VexumiColors.of(ctx);
                              return Container(
                                height: _rulerHeight,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                                alignment: Alignment.centerLeft,
                                decoration: BoxDecoration(
                                  color: c.surfaceElevated,
                                  border: Border(
                                    right: BorderSide(color: c.border),
                                    bottom: BorderSide(color: c.border),
                                  ),
                                ),
                                child: TimelineModeSwitch(
                                  graphMode: false,
                                  onChanged: _setGraphMode,
                                  isRu: s.isRu,
                                  compact: widget.isCompact,
                                ),
                              );
                            },
                          ),
                          Expanded(
                            child: Listener(
                              behavior: HitTestBehavior.opaque,
                              onPointerSignal: _retainVerticalWheel,
                              child: ListView.builder(
                              controller: _vScrollHeaders,
                              itemCount: project.tracks.length,
                              itemExtent: _trackHeight,
                              itemBuilder: (ctx, i) {
                                final track = project.tracks[i];
                                return _TrackHeaderTile(
                                  track: track,
                                  strings: s,
                                  compact: widget.isCompact,
                                  isSelected: selectedTrackIds
                                      .contains(track.id),
                                  onSelect: () => _activateTrack(track.id),
                                  onReorder: (sourceId) =>
                                      projNotifier.reorderTrack(
                                          sourceId, track.id),
                                  onDuplicate: () => projNotifier
                                      .duplicateTracks({track.id}),
                                  onDelete: () =>
                                      _confirmDeleteTracks({track.id}),
                                  onToggleHidden: () =>
                                      projNotifier.toggleTrackHidden(track.id),
                                  onToggleMute: () =>
                                      projNotifier.toggleTrackMute(track.id),
                                  onToggleLock: () =>
                                      projNotifier.toggleTrackLock(track.id),
                                );
                              },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      key: _lanesViewportKey,
                      child: LayoutBuilder(
                        builder: (ctx, viewportConstraints) {
                          final viewportWidth = viewportConstraints.maxWidth;
                          final totalWidth =
                              math.max(viewportWidth, contentWidth);
                          _totalContentWidth = totalWidth;
                          return DragTarget<Object>(
                            onWillAcceptWithDetails: (details) {
                              final data = details.data;
                              return data is MediaAsset || data is String;
                            },
                            onMove: (details) {
                              final box = _lanesViewportKey.currentContext
                                  ?.findRenderObject() as RenderBox?;
                              if (box == null) return;
                              final local = box.globalToLocal(details.offset);
                              final scrollX =
                                  _hScroll.hasClients ? _hScroll.offset : 0.0;
                              final dropUs = projNotifier.snapCandidateUs(
                                _pxToUs(
                                  math.max(0.0, scrollX + local.dx),
                                  pxPerSec,
                                ),
                              );
                              int durUs = 4000000;
                              if (details.data is MediaAsset) {
                                durUs = (details.data as MediaAsset).durationUs;
                              }
                              setState(() {
                                _activeSnapLineUs = dropUs;
                                _mediaHoverStartUs = dropUs;
                                _mediaHoverDurationUs = durUs;
                              });
                            },
                            onLeave: (_) {
                              setState(() {
                                _activeSnapLineUs = null;
                                _mediaHoverTrackId = null;
                                _mediaHoverStartUs = null;
                                _mediaHoverDurationUs = null;
                              });
                            },
                            onAcceptWithDetails: (details) {
                              final box = _lanesViewportKey.currentContext
                                  ?.findRenderObject() as RenderBox?;
                              final local = box != null
                                  ? box.globalToLocal(details.offset)
                                  : Offset.zero;
                              final scrollX =
                                  _hScroll.hasClients ? _hScroll.offset : 0.0;
                              final dropUs = projNotifier.snapCandidateUs(
                                _pxToUs(
                                  math.max(0.0, scrollX + local.dx),
                                  pxPerSec,
                                ),
                              );
                              setState(() {
                                _activeSnapLineUs = null;
                                _mediaHoverTrackId = null;
                                _mediaHoverStartUs = null;
                                _mediaHoverDurationUs = null;
                              });
                              final data = details.data;
                              if (data is MediaAsset) {
                                projNotifier.addAssetToTimeline(
                                  data,
                                  startUs: dropUs,
                                );
                              } else if (data is String && data.isNotEmpty) {
                                projNotifier.addTextClip(
                                  content: data,
                                  startUs: dropUs,
                                );
                              }
                            },
                            builder: (ctx, rootCandidate, _) {
                              return Listener(
                                onPointerSignal: _retainVerticalWheel,
                                child: Stack(
                                  children: [
                                    Scrollbar(
                                      controller: _hScroll,
                                      thumbVisibility: true,
                                      child: SingleChildScrollView(
                                        controller: _hScroll,
                                        scrollDirection: Axis.horizontal,
                                        child: SizedBox(
                                          width: math.max(
                                              viewportWidth, contentWidth),
                                          child: AnimatedBuilder(
                                            animation: _hScroll,
                                            builder: (ctx, _) {
                                          final scrollX = _hScroll.hasClients
                                              ? _hScroll.offset
                                              : 0.0;
                                          final visibleStartUs = _pxToUs(
                                            math.max(0.0, scrollX - 240),
                                            pxPerSec,
                                          );
                                          final visibleEndUs = _pxToUs(
                                            scrollX + viewportWidth + 240,
                                            pxPerSec,
                                          );

                                          return Stack(
                                            children: [
                                              Column(
                                                children: [
                                                  GestureDetector(
                                                    key: const ValueKey(
                                                        'timeline_ruler'),
                                                    behavior: HitTestBehavior
                                                        .opaque,
                                                    onTapDown: (d) {
                                                      final hitMarker =
                                                          _markerNearGlobalX(
                                                        d.globalPosition.dx,
                                                        tolerancePx: 8.0,
                                                      );
                                                      if (hitMarker != null) {
                                                        playbackNotifier.seekUs(
                                                            hitMarker
                                                                .positionUs);
                                                        return;
                                                      }
                                                      _scrubFromGlobalX(
                                                        d.globalPosition.dx,
                                                        isAutoScrolling: false,
                                                      );
                                                    },
                                                    onSecondaryTapUp: (d) =>
                                                        _showRulerContextMenu(
                                                            d.globalPosition),
                                                    onHorizontalDragStart: (d) =>
                                                        _beginPlayheadScrub(
                                                            d.globalPosition),
                                                    onHorizontalDragUpdate:
                                                        (d) =>
                                                            _updatePlayheadScrub(
                                                                d.globalPosition),
                                                    onHorizontalDragEnd: (_) =>
                                                        _endPlayheadScrub(),
                                                    onHorizontalDragCancel:
                                                        _endPlayheadScrub,
                                                    child: Listener(
                                                      behavior: HitTestBehavior.opaque,
                                                      onPointerSignal: (signal) =>
                                                          _zoomRuler(signal, pxPerSec),
                                                      child: SizedBox(
                                                      height: _rulerHeight,
                                                      width: totalWidth,
                                                      child: Builder(
                                                        builder: (ctx) {
                                                          final c =
                                                              VexumiColors.of(
                                                                  ctx);
                                                          final fontFamily =
                                                              Theme.of(ctx)
                                                                  .textTheme
                                                                  .bodyMedium
                                                                  ?.fontFamily;
                                                          return CustomPaint(
                                                            painter:
                                                                _TimeRulerPainter(
                                                              pxPerSec:
                                                                  pxPerSec,
                                                              visibleStartUs:
                                                                  visibleStartUs,
                                                              visibleEndUs:
                                                                  visibleEndUs,
                                                              markers: project
                                                                  .markers,
                                                              palette: c,
                                                              fontFamily:
                                                                  fontFamily,
                                                            ),
                                                          );
                                                        },
                                                      ),
                                                      ),
                                                    ),
                                                  ),
                                                  Expanded(
                                                    child: ListView.builder(
                                                      controller: _vScrollLanes,
                                                      itemCount:
                                                          project.tracks.length,
                                                      itemExtent: _trackHeight,
                                                      itemBuilder:
                                                          (ctx, trackIdx) {
                                                        final track = project
                                                            .tracks[trackIdx];
                                                        // Keep dragged clip in its original track lane during the gesture
                                                        // so its GestureDetector is NEVER unmounted mid-drag.
                                                        final allOnTrack =
                                                            _clipsByTrackId[
                                                                    track.id] ??
                                                                const <TimelineClip>[];
                                                        final trackClips =
                                                            <TimelineClip>[];
                                                        for (final cl
                                                            in allOnTrack) {
                                                          if (cl.id ==
                                                              _draggingClipId) {
                                                            trackClips.add(cl);
                                                            continue;
                                                          }
                                                          final sUs = cl
                                                              .timelineStartUs;
                                                          final dUs =
                                                              cl.durationUs;
                                                          if ((sUs + dUs) >=
                                                                  visibleStartUs &&
                                                              sUs <=
                                                                  visibleEndUs) {
                                                            trackClips.add(cl);
                                                          }
                                                        }

                                                        return _TrackLane(
                                                          track: track,
                                                          clips: trackClips,
                                                          projectTracks:
                                                              project.tracks,
                                                          assetsById:
                                                              _assetsById,
                                                          clipGroupByGroupId:
                                                              _clipGroupByGroupId,
                                                          resolveLinkedGroup:
                                                              (cl) =>
                                                                  _resolveLinkedGroupCached(
                                                                      project,
                                                                      cl),
                                                          currentTrackIdx:
                                                              trackIdx,
                                                          trackHeight:
                                                              _trackHeight,
                                                          pxPerSec: pxPerSec,
                                                          editTool: editTool,
                                                          strings: s,
                                                          selectedClipIds:
                                                              selectedClipIds,
                                                          draggingClipId:
                                                              _draggingClipId,
                                                          dragPreviewStartUs:
                                                              _dragPreviewStartUs,
                                                          dragPreviewDurationUs:
                                                              _dragPreviewDurationUs,
                                                          dragPreviewByClip:
                                                              _dragPreviewByClip,
                                                          isHoverTargetTrack:
                                                              _dragPreviewTrackId ==
                                                                      track
                                                                          .id ||
                                                                  _mediaHoverTrackId ==
                                                                      track.id,
                                                          mediaHoverStartUs:
                                                              _mediaHoverTrackId ==
                                                                      track.id
                                                                  ? _mediaHoverStartUs
                                                                  : null,
                                                          mediaHoverDurationUs:
                                                              _mediaHoverTrackId ==
                                                                      track.id
                                                                  ? _mediaHoverDurationUs
                                                                  : null,
                                                          onHoverMedia:
                                                              (asset, localDx) {
                                                            final dropUs =
                                                                projNotifier
                                                                    .snapCandidateUs(
                                                              _pxToUs(localDx,
                                                                  pxPerSec),
                                                            );
                                                            setState(() {
                                                              _mediaHoverTrackId =
                                                                  track.id;
                                                              _mediaHoverStartUs =
                                                                  dropUs;
                                                              _mediaHoverDurationUs =
                                                                  asset
                                                                      .durationUs;
                                                              _activeSnapLineUs =
                                                                  dropUs;
                                                            });
                                                          },
                                                          onLeaveMedia: () {
                                                            if (_mediaHoverTrackId ==
                                                                track.id) {
                                                              setState(() {
                                                                _mediaHoverTrackId =
                                                                    null;
                                                                _mediaHoverStartUs =
                                                                    null;
                                                                _mediaHoverDurationUs =
                                                                    null;
                                                                _activeSnapLineUs =
                                                                    null;
                                                              });
                                                            }
                                                          },
                                                          onDropMedia:
                                                              (asset, localDx) {
                                                            final dropUs =
                                                                projNotifier
                                                                    .snapCandidateUs(
                                                              _pxToUs(localDx,
                                                                  pxPerSec),
                                                            );
                                                            setState(() {
                                                              _mediaHoverTrackId =
                                                                  null;
                                                              _mediaHoverStartUs =
                                                                  null;
                                                              _mediaHoverDurationUs =
                                                                  null;
                                                              _activeSnapLineUs =
                                                                  null;
                                                            });
                                                            projNotifier
                                                                .addAssetToTimeline(
                                                              asset,
                                                              trackId: track.id,
                                                              startUs: dropUs,
                                                            );
                                                          },
                                                          onDropTextPreset:
                                                              (text, localDx) {
                                                            final dropUs =
                                                                projNotifier
                                                                    .snapCandidateUs(
                                                              _pxToUs(localDx,
                                                                  pxPerSec),
                                                            );
                                                            setState(() {
                                                              _mediaHoverTrackId =
                                                                  null;
                                                              _mediaHoverStartUs =
                                                                  null;
                                                              _mediaHoverDurationUs =
                                                                  null;
                                                              _activeSnapLineUs =
                                                                  null;
                                                            });
                                                            projNotifier
                                                                .addTextClip(
                                                              trackId: track.id,
                                                              startUs: dropUs,
                                                              content: text,
                                                            );
                                                          },
                                                          onTapEmptyLane:
                                                              (localDx) {
                                                            playbackNotifier
                                                                .selectClip(
                                                                    null);
                                                            _scrubToLocalX(
                                                                localDx,
                                                                pxPerSec);
                                                          },
                                                          onMarqueeStart:
                                                              _beginMarqueeSelection,
                                                          onMarqueeUpdate:
                                                              _updateMarqueeSelection,
                                                          onMarqueeEnd:
                                                              _endMarqueeSelection,
                                                          onSelectClip: (id) =>
                                                              _activateClip(id),
                                                          onSplitClip: (id) {
                                                            if (!ref.read(playbackProvider).selectedClipIds
                                                                .contains(id)) {
                                                              playbackNotifier
                                                                  .selectClip(id);
                                                            }
                                                            projNotifier
                                                                .splitClipAtPlayhead(
                                                                    clipId: id);
                                                          },
                                                          onDuplicateClip:
                                                              (id) {
                                                            if (!ref.read(playbackProvider).selectedClipIds
                                                                .contains(id)) {
                                                              playbackNotifier
                                                                  .selectClip(id);
                                                            }
                                                            projNotifier
                                                                .duplicateSelectedClips();
                                                          },
                                                          onDeleteClip: (id) {
                                                            if (!ref.read(playbackProvider).selectedClipIds
                                                                .contains(id)) {
                                                              playbackNotifier
                                                                  .selectClip(id);
                                                            }
                                                            projNotifier
                                                                .deleteSelectedClips();
                                                          },
                                                          onRippleDeleteClip:
                                                              (id) {
                                                            if (!ref
                                                                .read(
                                                                    playbackProvider)
                                                                .selectedClipIds
                                                                .contains(id)) {
                                                              playbackNotifier
                                                                  .selectClip(
                                                                      id);
                                                            }
                                                            projNotifier
                                                                .rippleDeleteSelectedClips();
                                                          },
                                                          onClipDragStart:
                                                              (clip) {
                                                            _activateClip(clip.id,
                                                                forDrag: true);
                                                            final selected =
                                                                ref
                                                                    .read(
                                                                        playbackProvider)
                                                                    .selectedClipIds;
                                                            final lockedTrackIds =
                                                                project.tracks
                                                                    .where((t) =>
                                                                        t.locked)
                                                                    .map((t) =>
                                                                        t.id)
                                                                    .toSet();
                                                            final altIndependent =
                                                                _independentAvTrimMode ||
                                                                    HardwareKeyboard
                                                                        .instance
                                                                        .isAltPressed;
                                                            final group = <String,
                                                                ({
                                                                int startUs,
                                                                String trackId
                                                              })>{};
                                                            for (final c in project
                                                                .clips) {
                                                              if (selected
                                                                  .contains(
                                                                      c.id)) {
                                                                if (!altIndependent) {
                                                                  final members =
                                                                      RippleEditRules
                                                                          .resolveClipGroup(
                                                                    project,
                                                                    c,
                                                                    includeLinkedAv:
                                                                        true,
                                                                  );
                                                                  if (members.length >
                                                                          1 &&
                                                                      members.any((m) =>
                                                                          lockedTrackIds
                                                                              .contains(m.trackId))) {
                                                                    projNotifier.setErrorBanner(
                                                                      s.isRu
                                                                          ? 'Невозможно переместить группу: одна из дорожек заблокирована.'
                                                                          : 'Cannot move group: a member track is locked.',
                                                                    );
                                                                    continue;
                                                                  }
                                                                  for (final m
                                                                      in members) {
                                                                    if (!lockedTrackIds
                                                                        .contains(
                                                                            m.trackId)) {
                                                                      group.putIfAbsent(
                                                                        m.id,
                                                                        () => (
                                                                          startUs:
                                                                              m.timelineStartUs,
                                                                          trackId:
                                                                              m.trackId,
                                                                        ),
                                                                      );
                                                                    }
                                                                  }
                                                                } else if (!lockedTrackIds
                                                                    .contains(
                                                                        c.trackId)) {
                                                                  group[c.id] = (
                                                                    startUs: c
                                                                        .timelineStartUs,
                                                                    trackId:
                                                                        c.trackId,
                                                                  );
                                                                }
                                                              }
                                                            }
                                                            if (!altIndependent) {
                                                              final members =
                                                                  RippleEditRules
                                                                      .resolveClipGroup(
                                                                project,
                                                                clip,
                                                                includeLinkedAv:
                                                                    true,
                                                              );
                                                              if (members.length >
                                                                      1 &&
                                                                  members.any((m) =>
                                                                      lockedTrackIds
                                                                          .contains(
                                                                              m.trackId))) {
                                                                projNotifier
                                                                    .setErrorBanner(
                                                                  s.isRu
                                                                      ? 'Невозможно переместить группу: одна из дорожек заблокирована.'
                                                                      : 'Cannot move group: a member track is locked.',
                                                                );
                                                              } else {
                                                                for (final m
                                                                    in members) {
                                                                  if (!lockedTrackIds
                                                                      .contains(
                                                                          m.trackId)) {
                                                                    group
                                                                        .putIfAbsent(
                                                                      m.id,
                                                                      () => (
                                                                        startUs: m
                                                                            .timelineStartUs,
                                                                        trackId:
                                                                            m.trackId,
                                                                      ),
                                                                    );
                                                                  }
                                                                }
                                                              }
                                                            } else if (!lockedTrackIds
                                                                .contains(
                                                                    clip.trackId)) {
                                                              group.putIfAbsent(
                                                                clip.id,
                                                                () => (
                                                                  startUs: clip
                                                                      .timelineStartUs,
                                                                  trackId:
                                                                      clip.trackId,
                                                                ),
                                                              );
                                                            }
                                                            setState(() {
                                                              _draggingClipId =
                                                                  clip.id;
                                                              _dragPreviewStartUs =
                                                                  clip.timelineStartUs;
                                                              _dragPreviewDurationUs =
                                                                  clip.durationUs;
                                                              _dragPreviewTrackId =
                                                                  clip.trackId;
                                                              _dragGroupOrigin =
                                                                  group;
                                                              _dragPreviewByClip =
                                                                  const {};
                                                              _activeTrimIsHead =
                                                                  false;
                                                              _activeTrimIsRipple =
                                                                  false;
                                                              _activeTrimIsIndependentAv =
                                                                  false;
                                                              _activeToolDeltaUs =
                                                                  0;
                                                            });
                                                          },
                                                          onClipMoveUpdate: (clip,
                                                              newStartUs,
                                                              trackDelta) {
                                                            final rawDeltaUs =
                                                                newStartUs -
                                                                    clip.timelineStartUs;
                                                            if (editTool ==
                                                                TimelineEditTool
                                                                    .slip) {
                                                              // Slip Edit: dragging right moves content later (decreases sourceInUs).
                                                              final slipDeltaUs =
                                                                  -rawDeltaUs;
                                                              final res =
                                                                  projNotifier
                                                                      .previewSlipClip(
                                                                clip.id,
                                                                timelineDeltaUs:
                                                                    slipDeltaUs,
                                                              );
                                                              if (!res
                                                                  .canEdit) {
                                                                if (res.blockedReason !=
                                                                    null) {
                                                                  projNotifier.setErrorBanner(
                                                                      res.blockedReason!);
                                                                }
                                                                return;
                                                              }
                                                              setState(() {
                                                                _activeToolDeltaUs =
                                                                    slipDeltaUs;
                                                                _dragPreviewByClip = {
                                                                  for (final e
                                                                      in res
                                                                          .previewByClip
                                                                          .entries)
                                                                    e.key:
                                                                        _ClipDragPreview(
                                                                      startUs: e
                                                                          .value
                                                                          .startUs,
                                                                      trackId: project
                                                                              .clipById(e.key)
                                                                              ?.trackId ??
                                                                          clip.trackId,
                                                                      trackDelta:
                                                                          0,
                                                                      durationUs: e
                                                                          .value
                                                                          .durationUs,
                                                                      sourceInUs: e
                                                                          .value
                                                                          .sourceInUs,
                                                                    ),
                                                                };
                                                                _activeSnapLineUs =
                                                                    null;
                                                              });
                                                              return;
                                                            }

                                                            if (editTool ==
                                                                TimelineEditTool
                                                                    .slide) {
                                                              final probe =
                                                                  projNotifier
                                                                      .previewSlideClip(
                                                                clip.id,
                                                                timelineDeltaUs:
                                                                    0,
                                                              );
                                                              if (!probe
                                                                  .canEdit) {
                                                                if (probe
                                                                        .blockedReason !=
                                                                    null) {
                                                                  projNotifier.setErrorBanner(
                                                                      probe.blockedReason!);
                                                                }
                                                                return;
                                                              }
                                                              final snapEval =
                                                                  projNotifier
                                                                      .evaluateSnap(
                                                                newStartUs,
                                                                candidateDurationUs:
                                                                    clip.durationUs,
                                                                excludeClipIds: probe
                                                                        .involvedClipIds
                                                                        .isEmpty
                                                                    ? {clip.id}
                                                                    : probe
                                                                        .involvedClipIds,
                                                                zoomPxPerSec:
                                                                    pxPerSec,
                                                                previousSnapLineUs:
                                                                    _activeSnapLineUs,
                                                              );
                                                              final res =
                                                                  projNotifier
                                                                      .previewSlideClip(
                                                                clip.id,
                                                                newStartUs:
                                                                    snapEval
                                                                        .snappedUs,
                                                              );
                                                              final selfPrev = res
                                                                      .previewByClip[
                                                                  clip.id];
                                                              setState(() {
                                                                _activeToolDeltaUs = (selfPrev
                                                                            ?.startUs ??
                                                                        clip.timelineStartUs) -
                                                                    clip.timelineStartUs;
                                                                _dragPreviewByClip = {
                                                                  for (final e
                                                                      in res
                                                                          .previewByClip
                                                                          .entries)
                                                                    e.key:
                                                                        _ClipDragPreview(
                                                                      startUs: e
                                                                          .value
                                                                          .startUs,
                                                                      trackId: project
                                                                              .clipById(e.key)
                                                                              ?.trackId ??
                                                                          clip.trackId,
                                                                      trackDelta:
                                                                          0,
                                                                      durationUs: e
                                                                          .value
                                                                          .durationUs,
                                                                      sourceInUs: e
                                                                          .value
                                                                          .sourceInUs,
                                                                    ),
                                                                };
                                                                _dragPreviewStartUs =
                                                                    selfPrev
                                                                        ?.startUs;
                                                                _activeSnapLineUs =
                                                                    snapEval
                                                                        .snapLineUs;
                                                              });
                                                              return;
                                                            }

                                                            if (editTool ==
                                                                TimelineEditTool
                                                                    .roll) {
                                                              final probe =
                                                                  projNotifier
                                                                      .previewRollEditClips(
                                                                leftClipId:
                                                                    clip.id,
                                                                timelineDeltaUs:
                                                                    0,
                                                              );
                                                              if (!probe
                                                                  .canEdit) {
                                                                if (probe
                                                                        .blockedReason !=
                                                                    null) {
                                                                  projNotifier.setErrorBanner(
                                                                      probe.blockedReason!);
                                                                }
                                                                return;
                                                              }
                                                              final candBoundary =
                                                                  clip.timelineEndUs +
                                                                      rawDeltaUs;
                                                              final snapEval =
                                                                  projNotifier
                                                                      .evaluateSnap(
                                                                candBoundary,
                                                                excludeClipIds:
                                                                    probe.involvedClipIds,
                                                                zoomPxPerSec:
                                                                    pxPerSec,
                                                                previousSnapLineUs:
                                                                    _activeSnapLineUs,
                                                              );
                                                              final res =
                                                                  projNotifier
                                                                      .previewRollEditClips(
                                                                leftClipId:
                                                                    clip.id,
                                                                newBoundaryUs:
                                                                    snapEval
                                                                        .snappedUs,
                                                              );
                                                              setState(() {
                                                                _activeToolDeltaUs = (res
                                                                            .boundaryUs ??
                                                                        clip.timelineEndUs) -
                                                                    clip.timelineEndUs;
                                                                _dragPreviewByClip = {
                                                                  for (final e
                                                                      in res
                                                                          .previewByClip
                                                                          .entries)
                                                                    e.key:
                                                                        _ClipDragPreview(
                                                                      startUs: e
                                                                          .value
                                                                          .startUs,
                                                                      trackId: project
                                                                              .clipById(e.key)
                                                                              ?.trackId ??
                                                                          clip.trackId,
                                                                      trackDelta:
                                                                          0,
                                                                      durationUs: e
                                                                          .value
                                                                          .durationUs,
                                                                      sourceInUs: e
                                                                          .value
                                                                          .sourceInUs,
                                                                    ),
                                                                };
                                                                _activeSnapLineUs =
                                                                    snapEval.snapLineUs ??
                                                                        res.boundaryUs;
                                                              });
                                                              return;
                                                            }

                                                            final snapEval =
                                                                projNotifier
                                                                    .evaluateSnap(
                                                              newStartUs,
                                                              candidateDurationUs:
                                                                  clip.durationUs,
                                                              excludeClipIds:
                                                                  _dragGroupOrigin
                                                                      .keys
                                                                      .toSet(),
                                                              zoomPxPerSec:
                                                                  pxPerSec,
                                                              previousSnapLineUs:
                                                                  _activeSnapLineUs,
                                                            );
                                                            final snapped =
                                                                snapEval
                                                                    .snappedUs;
                                                            final minOriginStart =
                                                                _dragGroupOrigin
                                                                        .isEmpty
                                                                    ? clip
                                                                        .timelineStartUs
                                                                    : _dragGroupOrigin
                                                                        .values
                                                                        .map((o) =>
                                                                            o.startUs)
                                                                        .reduce(
                                                                            math.min);
                                                            final delta = math.max(
                                                              -minOriginStart,
                                                              snapped -
                                                                  clip.timelineStartUs,
                                                            );
                                                            final preview = <String,
                                                                _ClipDragPreview>{};
                                                            for (final entry
                                                                in _dragGroupOrigin
                                                                    .entries) {
                                                              final origin =
                                                                  entry.value;
                                                              final originTrackIdx =
                                                                  project.tracks
                                                                      .indexWhere((t) =>
                                                                          t.id ==
                                                                          origin
                                                                              .trackId);
                                                              final candIdx =
                                                                  (originTrackIdx +
                                                                          trackDelta)
                                                                      .clamp(
                                                                0,
                                                                project.tracks
                                                                        .length -
                                                                    1,
                                                              );
                                                              final candTrack =
                                                                  project.tracks[
                                                                      candIdx];
                                                              final movingKind =
                                                                  project
                                                                          .clipById(
                                                                              entry.key)
                                                                          ?.kind ??
                                                                      clip.kind;
                                                              final allow =
                                                                  _isCompatible(
                                                                          movingKind,
                                                                          candTrack
                                                                              .kind) &&
                                                                      !candTrack
                                                                          .locked;
                                                              preview[entry.key] =
                                                                  _ClipDragPreview(
                                                                startUs: math.max(
                                                                    0,
                                                                    origin.startUs +
                                                                        delta),
                                                                trackId: allow
                                                                    ? candTrack.id
                                                                    : origin
                                                                        .trackId,
                                                                trackDelta: allow
                                                                    ? candIdx -
                                                                        originTrackIdx
                                                                    : 0,
                                                              );
                                                            }
                                                            setState(() {
                                                              _dragPreviewByClip =
                                                                  preview;
                                                              _dragPreviewStartUs =
                                                                  preview[clip.id]
                                                                          ?.startUs ??
                                                                      snapped;
                                                              _dragPreviewTrackId =
                                                                  preview[clip.id]
                                                                      ?.trackId;
                                                              _activeSnapLineUs =
                                                                  snapEval
                                                                      .snapLineUs;
                                                            });
                                                          },
                                                          onClipMoveEnd:
                                                              (clip) {
                                                            final pendingDelta =
                                                                _activeToolDeltaUs;
                                                            if (editTool !=
                                                                TimelineEditTool
                                                                    .select) {
                                                              setState(() {
                                                                _draggingClipId =
                                                                    null;
                                                                _dragPreviewStartUs =
                                                                    null;
                                                                _dragPreviewDurationUs =
                                                                    null;
                                                                _dragPreviewTrackId =
                                                                    null;
                                                                _dragPreviewByClip =
                                                                    const {};
                                                                _dragGroupOrigin =
                                                                    const {};
                                                                _activeSnapLineUs =
                                                                    null;
                                                                _activeToolDeltaUs =
                                                                    0;
                                                              });
                                                              if (editTool ==
                                                                  TimelineEditTool
                                                                      .slip) {
                                                                projNotifier
                                                                    .slipClip(
                                                                  clip.id,
                                                                  timelineDeltaUs:
                                                                      pendingDelta,
                                                                );
                                                              } else if (editTool ==
                                                                  TimelineEditTool
                                                                      .slide) {
                                                                projNotifier
                                                                    .slideClip(
                                                                  clip.id,
                                                                  timelineDeltaUs:
                                                                      pendingDelta,
                                                                );
                                                              } else if (editTool ==
                                                                  TimelineEditTool
                                                                      .roll) {
                                                                projNotifier
                                                                    .rollEditClips(
                                                                  leftClipId:
                                                                      clip.id,
                                                                  timelineDeltaUs:
                                                                      pendingDelta,
                                                                );
                                                              }
                                                              return;
                                                            }

                                                            final targets = <
                                                                String,
                                                                ({
                                                                String trackId,
                                                                int startUs
                                                              })>{};
                                                            if (_dragPreviewByClip
                                                                .isNotEmpty) {
                                                              for (final entry
                                                                  in _dragPreviewByClip
                                                                      .entries) {
                                                                targets[
                                                                    entry.key] = (
                                                                  trackId: entry
                                                                      .value
                                                                      .trackId,
                                                                  startUs: entry
                                                                      .value
                                                                      .startUs,
                                                                );
                                                              }
                                                            } else {
                                                              targets[clip.id] = (
                                                                trackId:
                                                                    _dragPreviewTrackId ??
                                                                        clip.trackId,
                                                                startUs:
                                                                    _dragPreviewStartUs ??
                                                                        clip.timelineStartUs,
                                                              );
                                                            }
                                                            setState(() {
                                                              _draggingClipId =
                                                                  null;
                                                              _dragPreviewStartUs =
                                                                  null;
                                                              _dragPreviewDurationUs =
                                                                  null;
                                                              _dragPreviewTrackId =
                                                                  null;
                                                              _dragPreviewByClip =
                                                                  const {};
                                                              _dragGroupOrigin =
                                                                  const {};
                                                              _activeSnapLineUs =
                                                                  null;
                                                              _activeToolDeltaUs =
                                                                  0;
                                                            });
                                                            projNotifier
                                                                .moveSelectedClips(
                                                                    targets);
                                                          },
                                                          onClipTrimUpdate:
                                                              (clip, newStart,
                                                                  newDur,
                                                                  isHeadTrim) {
                                                            if (editTool ==
                                                                TimelineEditTool
                                                                    .roll) {
                                                              final probe =
                                                                  projNotifier
                                                                      .previewRollEditClips(
                                                                leftClipId:
                                                                    isHeadTrim
                                                                        ? null
                                                                        : clip.id,
                                                                rightClipId:
                                                                    isHeadTrim
                                                                        ? clip.id
                                                                        : null,
                                                                timelineDeltaUs:
                                                                    0,
                                                              );
                                                              if (!probe
                                                                  .canEdit) {
                                                                if (probe
                                                                        .blockedReason !=
                                                                    null) {
                                                                  projNotifier.setErrorBanner(
                                                                      probe.blockedReason!);
                                                                }
                                                                return;
                                                              }
                                                              final rawBoundary =
                                                                  isHeadTrim
                                                                      ? newStart
                                                                      : (newStart +
                                                                          newDur);
                                                              final snapEval =
                                                                  projNotifier
                                                                      .evaluateSnap(
                                                                rawBoundary,
                                                                excludeClipIds:
                                                                    probe.involvedClipIds,
                                                                zoomPxPerSec:
                                                                    pxPerSec,
                                                                previousSnapLineUs:
                                                                    _activeSnapLineUs,
                                                              );
                                                              final res =
                                                                  projNotifier
                                                                      .previewRollEditClips(
                                                                leftClipId:
                                                                    isHeadTrim
                                                                        ? null
                                                                        : clip.id,
                                                                rightClipId:
                                                                    isHeadTrim
                                                                        ? clip.id
                                                                        : null,
                                                                newBoundaryUs:
                                                                    snapEval
                                                                        .snappedUs,
                                                              );
                                                              final originBoundary =
                                                                  isHeadTrim
                                                                      ? clip.timelineStartUs
                                                                      : clip.timelineEndUs;
                                                              setState(() {
                                                                _activeTrimIsHead =
                                                                    isHeadTrim;
                                                                _activeToolDeltaUs = (res.boundaryUs ??
                                                                        originBoundary) -
                                                                    originBoundary;
                                                                _dragPreviewByClip = {
                                                                  for (final e
                                                                      in res
                                                                          .previewByClip
                                                                          .entries)
                                                                    e.key:
                                                                        _ClipDragPreview(
                                                                      startUs: e
                                                                          .value
                                                                          .startUs,
                                                                      trackId: project
                                                                              .clipById(e.key)
                                                                              ?.trackId ??
                                                                          clip.trackId,
                                                                      trackDelta:
                                                                          0,
                                                                      durationUs: e
                                                                          .value
                                                                          .durationUs,
                                                                      sourceInUs: e
                                                                          .value
                                                                          .sourceInUs,
                                                                    ),
                                                                };
                                                                _activeSnapLineUs =
                                                                    snapEval.snapLineUs ??
                                                                        res.boundaryUs;
                                                              });
                                                              return;
                                                            }
                                                            final isRipple =
                                                                _rippleTrimMode ||
                                                                    HardwareKeyboard
                                                                        .instance
                                                                        .isShiftPressed;
                                                            final isIndependentAv =
                                                                _independentAvTrimMode ||
                                                                    HardwareKeyboard
                                                                        .instance
                                                                        .isAltPressed;
                                                            var effStart =
                                                                newStart;
                                                            var effDur = newDur;
                                                            int? snapLineUs;

                                                            if (isHeadTrim) {
                                                              final snapEval =
                                                                  projNotifier
                                                                      .evaluateSnap(
                                                                newStart,
                                                                excludeClipId:
                                                                    clip.id,
                                                                zoomPxPerSec:
                                                                    pxPerSec,
                                                                previousSnapLineUs:
                                                                    _activeSnapLineUs,
                                                              );
                                                              final snappedStart =
                                                                  snapEval.snappedUs
                                                                      .clamp(
                                                                0,
                                                                clip.timelineEndUs -
                                                                    80000,
                                                              );
                                                              effStart =
                                                                  snappedStart;
                                                              effDur = clip
                                                                      .timelineEndUs -
                                                                  snappedStart;
                                                              snapLineUs = isRipple
                                                                  ? null
                                                                  : snapEval
                                                                      .snapLineUs;
                                                            } else {
                                                              final rawEnd =
                                                                  newStart +
                                                                      newDur;
                                                              final snapEval =
                                                                  projNotifier
                                                                      .evaluateSnap(
                                                                rawEnd,
                                                                excludeClipId:
                                                                    clip.id,
                                                                zoomPxPerSec:
                                                                    pxPerSec,
                                                                previousSnapLineUs:
                                                                    _activeSnapLineUs,
                                                              );
                                                              var snappedDur =
                                                                  math.max(
                                                                80000,
                                                                snapEval.snappedUs -
                                                                    newStart,
                                                              );
                                                              if (clip.kind ==
                                                                      ClipKind
                                                                          .video ||
                                                                  clip.kind ==
                                                                      ClipKind
                                                                          .audio) {
                                                                final maxDur = ((clip
                                                                                .maxSourceDurationUs -
                                                                            clip.sourceInUs) /
                                                                        clip.speed)
                                                                    .floor();
                                                                if (maxDur >
                                                                        80000 &&
                                                                    snappedDur >
                                                                        maxDur) {
                                                                  snappedDur =
                                                                      maxDur;
                                                                }
                                                              }
                                                              effDur =
                                                                  snappedDur;
                                                              snapLineUs =
                                                                  snapEval
                                                                      .snapLineUs;
                                                            }

                                                            Map<String,
                                                                    _ClipDragPreview>
                                                                ripplePreview =
                                                                const {};
                                                            if (isRipple) {
                                                              final appliedDelta =
                                                                  clip.durationUs -
                                                                      effDur;
                                                              final srcIn = isHeadTrim &&
                                                                      (clip.kind ==
                                                                              ClipKind
                                                                                  .video ||
                                                                          clip.kind ==
                                                                              ClipKind
                                                                                  .audio)
                                                                  ? math.max(
                                                                      0,
                                                                      clip.sourceInUs +
                                                                          (appliedDelta *
                                                                                  clip.speed)
                                                                              .round(),
                                                                    )
                                                                  : clip
                                                                      .sourceInUs;
                                                              final computed =
                                                                  projNotifier
                                                                      .previewRippleTrim(
                                                                clip.id,
                                                                newStartUs:
                                                                    effStart,
                                                                newDurationUs:
                                                                    effDur,
                                                                newSourceInUs:
                                                                    srcIn,
                                                                isHeadTrim:
                                                                    isHeadTrim,
                                                              );
                                                              ripplePreview = {
                                                                for (final e
                                                                    in computed
                                                                        .entries)
                                                                  e.key:
                                                                      _ClipDragPreview(
                                                                    startUs: e
                                                                        .value
                                                                        .startUs,
                                                                    trackId: project
                                                                            .clipById(
                                                                                e.key)
                                                                            ?.trackId ??
                                                                        clip.trackId,
                                                                    trackDelta:
                                                                        0,
                                                                    durationUs: e
                                                                        .value
                                                                        .durationUs,
                                                                    sourceInUs: e
                                                                        .value
                                                                        .sourceInUs,
                                                                  ),
                                                              };
                                                              final selfPreview =
                                                                  ripplePreview[
                                                                      clip.id];
                                                              if (selfPreview !=
                                                                  null) {
                                                                effStart =
                                                                    selfPreview
                                                                        .startUs;
                                                                effDur =
                                                                    selfPreview
                                                                            .durationUs ??
                                                                        effDur;
                                                              }
                                                            } else if (isIndependentAv) {
                                                              final computed =
                                                                  projNotifier
                                                                      .previewIndependentTrimClip(
                                                                clip.id,
                                                                newStartUs:
                                                                    effStart,
                                                                newDurationUs:
                                                                    effDur,
                                                                isHeadTrim:
                                                                    isHeadTrim,
                                                              );
                                                              if (computed
                                                                  .canEdit) {
                                                                ripplePreview = {
                                                                  for (final e
                                                                      in computed
                                                                          .previewByClip
                                                                          .entries)
                                                                    e.key:
                                                                        _ClipDragPreview(
                                                                      startUs: e
                                                                          .value
                                                                          .startUs,
                                                                      trackId: project
                                                                              .clipById(e.key)
                                                                              ?.trackId ??
                                                                          clip.trackId,
                                                                      trackDelta:
                                                                          0,
                                                                      durationUs: e
                                                                          .value
                                                                          .durationUs,
                                                                      sourceInUs: e
                                                                          .value
                                                                          .sourceInUs,
                                                                    ),
                                                                };
                                                                final selfPreview =
                                                                    ripplePreview[
                                                                        clip.id];
                                                                if (selfPreview !=
                                                                    null) {
                                                                  effStart =
                                                                      selfPreview
                                                                          .startUs;
                                                                  effDur =
                                                                      selfPreview
                                                                              .durationUs ??
                                                                          effDur;
                                                                }
                                                              }
                                                            }

                                                            setState(() {
                                                              _activeTrimIsHead =
                                                                  isHeadTrim;
                                                              _activeTrimIsRipple =
                                                                  isRipple;
                                                              _activeTrimIsIndependentAv =
                                                                  isIndependentAv;
                                                              _dragPreviewByClip =
                                                                  ripplePreview;
                                                              _dragPreviewStartUs =
                                                                  effStart;
                                                              _dragPreviewDurationUs =
                                                                  effDur;
                                                              _activeSnapLineUs =
                                                                  snapLineUs;
                                                            });
                                                          },
                                                          onClipTrimEnd: (clip,
                                                              newStart,
                                                              newDur,
                                                              newSrcIn) {
                                                            final wasRipple =
                                                                _activeTrimIsRipple ||
                                                                    _rippleTrimMode ||
                                                                    HardwareKeyboard
                                                                        .instance
                                                                        .isShiftPressed;
                                                            final wasIndependentAv =
                                                                _activeTrimIsIndependentAv ||
                                                                    _independentAvTrimMode ||
                                                                    HardwareKeyboard
                                                                        .instance
                                                                        .isAltPressed;
                                                            final wasHead =
                                                                _activeTrimIsHead;
                                                            final pendingDelta =
                                                                _activeToolDeltaUs;
                                                            setState(() {
                                                              _draggingClipId =
                                                                  null;
                                                              _dragPreviewStartUs =
                                                                  null;
                                                              _dragPreviewDurationUs =
                                                                  null;
                                                              _dragPreviewTrackId =
                                                                  null;
                                                              _dragPreviewByClip =
                                                                  const {};
                                                              _activeSnapLineUs =
                                                                  null;
                                                              _activeTrimIsHead =
                                                                  false;
                                                              _activeTrimIsRipple =
                                                                  false;
                                                              _activeTrimIsIndependentAv =
                                                                  false;
                                                              _activeToolDeltaUs =
                                                                  0;
                                                            });
                                                            if (editTool ==
                                                                TimelineEditTool
                                                                    .roll) {
                                                              projNotifier
                                                                  .rollEditClips(
                                                                leftClipId:
                                                                    wasHead
                                                                        ? null
                                                                        : clip.id,
                                                                rightClipId:
                                                                    wasHead
                                                                        ? clip.id
                                                                        : null,
                                                                timelineDeltaUs:
                                                                    pendingDelta,
                                                              );
                                                              return;
                                                            }
                                                            if (wasRipple) {
                                                              projNotifier
                                                                  .rippleTrimClip(
                                                                clip.id,
                                                                newStartUs:
                                                                    newStart,
                                                                newDurationUs:
                                                                    newDur,
                                                                newSourceInUs:
                                                                    newSrcIn,
                                                                isHeadTrim:
                                                                    wasHead,
                                                              );
                                                            } else {
                                                              projNotifier
                                                                  .trimClip(
                                                                clip.id,
                                                                newStartUs:
                                                                    newStart,
                                                                newDurationUs:
                                                                    newDur,
                                                                newSourceInUs:
                                                                    newSrcIn,
                                                                independentAv:
                                                                    wasIndependentAv,
                                                                isHeadTrim:
                                                                    wasHead,
                                                              );
                                                            }
                                                          },
                                                          independentAvTrimMode:
                                                              _independentAvTrimMode,
                                                          onToggleIndependentAvTrim:
                                                              () => setState(() =>
                                                                  _independentAvTrimMode =
                                                                      !_independentAvTrimMode),
                                                        );
                                                      },
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              if (_marqueeStartContentPos !=
                                                      null &&
                                                  _marqueeCurrentContentPos !=
                                                      null)
                                                Builder(
                                                  builder: (_) {
                                                    final scrollY = _vScrollLanes
                                                            .hasClients
                                                        ? _vScrollLanes.offset
                                                        : 0.0;
                                                    final rect = Rect.fromPoints(
                                                      _marqueeStartContentPos!,
                                                      _marqueeCurrentContentPos!,
                                                    );
                                                    return Positioned(
                                                      left: rect.left,
                                                      top: _rulerHeight +
                                                          rect.top -
                                                          scrollY,
                                                      width: math.max(
                                                          1.0, rect.width),
                                                      height: math.max(
                                                          1.0, rect.height),
                                                      child: IgnorePointer(
                                                        child: Container(
                                                          decoration:
                                                              BoxDecoration(
                                                            color: _kSelectionBlue
                                                                .withValues(
                                                                    alpha:
                                                                        0.16),
                                                            border: Border.all(
                                                              color:
                                                                  _kSelectionBlue,
                                                              width: 1.2,
                                                            ),
                                                            borderRadius:
                                                                BorderRadius
                                                                    .circular(
                                                                        3),
                                                          ),
                                                        ),
                                                      ),
                                                    );
                                                  },
                                                ),
                                              if (_activeSnapLineUs != null)
                                                Positioned(
                                                  left: _usToPx(
                                                      _activeSnapLineUs!,
                                                      pxPerSec),
                                                  top: _rulerHeight,
                                                  bottom: 0,
                                                  child: IgnorePointer(
                                                    child: Builder(
                                                      builder: (ctx) =>
                                                          Container(
                                                        width: 1.5,
                                                        color:
                                                            VexumiColors.of(ctx)
                                                                .snapGuide,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                                    Positioned.fill(
                                      child: IgnorePointer(
                                        child: RepaintBoundary(
                                          child: Builder(
                                            builder: (ctx) => CustomPaint(
                                              painter: _PlayheadPainter(
                                                playheadUs:
                                                    playbackNotifier.playheadUs,
                                                scrollController: _hScroll,
                                                pxPerSec: pxPerSec,
                                                rulerHeight: _rulerHeight,
                                                color: VexumiColors.of(ctx)
                                                    .playhead,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (isExternalHoveringTimeline)
            Positioned.fill(
              child: IgnorePointer(
                child: Builder(
                  builder: (ctx) {
                    final c = VexumiColors.of(ctx);
                    return Container(
                      decoration: BoxDecoration(
                        color: c.primary.withValues(alpha: 0.10),
                        border: Border.all(color: c.primary, width: 2),
                      ),
                      alignment: Alignment.center,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        decoration: BoxDecoration(
                          color: c.surfaceElevated.withValues(alpha: 0.94),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: c.primary),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(FluentIcons.arrow_download_20_regular,
                                color: c.primary, size: 20),
                            const SizedBox(width: 10),
                            Text(
                              s.isRu
                                  ? 'Отпустите файлы для размещения на таймлайне'
                                  : 'Drop files here to place on timeline',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
        ],
      ),
        ),
      ),
    );
  }

  void _beginPlayheadScrub(Offset globalPosition) {
    if (ref.read(playbackProvider).isPlaying) {
      ref.read(playbackProvider.notifier).pause();
    }
    _isScrubbingPlayhead = true;
    _scrubPointerGlobalX = globalPosition.dx;
    _scrubFromGlobalX(globalPosition.dx, isAutoScrolling: false);
    _syncAutoScrollTicker();
  }

  void _updatePlayheadScrub(Offset globalPosition) {
    _scrubPointerGlobalX = globalPosition.dx;
    _scrubFromGlobalX(
      globalPosition.dx,
      isAutoScrolling: _autoScrollTicker.isActive,
    );
    _syncAutoScrollTicker();
  }

  void _endPlayheadScrub() {
    _isScrubbingPlayhead = false;
    _scrubPointerGlobalX = null;
    _lastAutoScrollElapsed = Duration.zero;
    if (_autoScrollTicker.isActive) {
      _autoScrollTicker.stop();
    }
    if (mounted) {
      ref.read(playbackProvider.notifier).flushPendingSeek();
    }
  }

  void _syncAutoScrollTicker() {
    if (!_isScrubbingPlayhead ||
        _scrubPointerGlobalX == null ||
        !_hScroll.hasClients) {
      if (_autoScrollTicker.isActive) {
        _autoScrollTicker.stop();
        _lastAutoScrollElapsed = Duration.zero;
      }
      return;
    }

    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      if (_autoScrollTicker.isActive) {
        _autoScrollTicker.stop();
        _lastAutoScrollElapsed = Duration.zero;
      }
      return;
    }

    final viewportWidth = box.size.width;
    final viewportLocalX =
        box.globalToLocal(Offset(_scrubPointerGlobalX!, 0)).dx;
    final velocity = computePlayheadEdgeScrollVelocityPxPerSec(
      viewportLocalX: viewportLocalX,
      viewportWidth: viewportWidth,
    );

    final maxScroll = _hScroll.position.maxScrollExtent;
    final atBound = (velocity > 0 && _hScroll.offset >= maxScroll) ||
        (velocity < 0 && _hScroll.offset <= 0.0);

    if (velocity != 0.0 && !atBound) {
      if (!_autoScrollTicker.isActive) {
        _lastAutoScrollElapsed = Duration.zero;
        _autoScrollTicker.start();
      }
    } else if (_autoScrollTicker.isActive) {
      _autoScrollTicker.stop();
      _lastAutoScrollElapsed = Duration.zero;
    }
  }

  void _onAutoScrollTick(Duration elapsed) {
    if (!mounted ||
        !_isScrubbingPlayhead ||
        _scrubPointerGlobalX == null ||
        !_hScroll.hasClients) {
      _endPlayheadScrub();
      return;
    }

    final dtSec = _lastAutoScrollElapsed == Duration.zero
        ? (1.0 / 60.0)
        : (elapsed - _lastAutoScrollElapsed).inMicroseconds / 1000000.0;
    _lastAutoScrollElapsed = elapsed;

    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      _endPlayheadScrub();
      return;
    }

    final viewportWidth = box.size.width;
    final viewportLocalX =
        box.globalToLocal(Offset(_scrubPointerGlobalX!, 0)).dx;
    final velocity = computePlayheadEdgeScrollVelocityPxPerSec(
      viewportLocalX: viewportLocalX,
      viewportWidth: viewportWidth,
    );

    if (velocity == 0.0) {
      _autoScrollTicker.stop();
      _lastAutoScrollElapsed = Duration.zero;
      return;
    }

    final maxScroll = _hScroll.position.maxScrollExtent;
    final nextScroll = computeNextAutoScrollOffset(
      currentOffset: _hScroll.offset,
      maxScrollExtent: maxScroll,
      velocityPxPerSec: velocity,
      dtSec: dtSec,
    );

    final moved = (nextScroll - _hScroll.offset).abs() > 0.01;
    if (moved) {
      _hScroll.jumpTo(nextScroll);
    }

    final contentX = nextScroll + viewportLocalX.clamp(0.0, viewportWidth);
    _scrubToContentX(contentX, isAutoScrolling: true);

    if (!moved) {
      _autoScrollTicker.stop();
      _lastAutoScrollElapsed = Duration.zero;
    }
  }

  void _scrubFromGlobalX(double globalX, {required bool isAutoScrolling}) {
    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final viewportWidth = box.size.width;
    final viewportLocalX = box.globalToLocal(Offset(globalX, 0)).dx;
    final scrollX = _hScroll.hasClients ? _hScroll.offset : 0.0;
    final contentX = scrollX + viewportLocalX.clamp(0.0, viewportWidth);
    _scrubToContentX(contentX, isAutoScrolling: isAutoScrolling);
  }

  void _scrubToContentX(double contentX, {required bool isAutoScrolling}) {
    // Scrubbing is a manual operation: pause playback once so audio and the
    // playback clock do not fight the seek requests.
    if (ref.read(playbackProvider).isPlaying) {
      ref.read(playbackProvider.notifier).pause();
    }
    final project = ref.read(projectProvider).project;
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final snapEnabled = ref.read(settingsProvider).snapEnabled;

    final clipPoints = (snapEnabled && !isAutoScrolling)
        ? <int>[
            0,
            for (final m in project.markers) m.positionUs,
            for (final cl in project.clips) ...[
              cl.timelineStartUs,
              cl.timelineEndUs,
            ],
          ]
        : const <int>[];

    final targetUs = computeScrubTargetUs(
      contentX: contentX.clamp(0.0, _totalContentWidth),
      zoomPxPerSec: pxPerSec,
      maxTimelineUs: _maxTimelineUs,
      fps: project.fps,
      snapEnabled: snapEnabled,
      isAutoScrolling: isAutoScrolling,
      clipBoundaryPointsUs: clipPoints,
    );
    ref.read(playbackProvider.notifier).seekUs(targetUs);
  }

  void _scrubToLocalX(double dx, double pxPerSec) {
    _scrubToContentX(dx, isAutoScrolling: false);
  }

  void _onPlayheadChangedForPlaybackFollow() {
    if (!mounted ||
        _isScrubbingPlayhead ||
        _draggingClipId != null ||
        !_hScroll.hasClients) {
      return;
    }
    if (!ref.read(playbackProvider).isPlaying) return;
    if (!ref.read(settingsProvider).followPlayhead) return;

    final box =
        _lanesViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;

    final viewportWidth = box.size.width;
    final pxPerSec = ref.read(playbackProvider).zoomPxPerSec;
    final posUs = ref.read(playbackProvider.notifier).playheadUs.value;
    final playheadX = _usToPx(posUs, pxPerSec);

    final nextScroll = computePlaybackFollowOffset(
      playheadX: playheadX,
      currentScrollOffset: _hScroll.offset,
      viewportWidth: viewportWidth,
      maxScrollExtent: _hScroll.position.maxScrollExtent,
    );
    if (nextScroll != null) {
      _hScroll.jumpTo(nextScroll);
    }
  }

  bool _isCompatible(ClipKind clipKind, TrackKind trackKind) {
    if (clipKind == ClipKind.audio) return trackKind == TrackKind.audio;
    if (clipKind == ClipKind.text) {
      return trackKind == TrackKind.text || trackKind == TrackKind.video;
    }
    return trackKind == TrackKind.video;
  }
}

class _TimelineToolbar extends StatelessWidget {
  const _TimelineToolbar({
    required this.strings,
    required this.hasSelection,
    this.canGroupSelection = false,
    this.hasGroupedInSelection = false,
    this.hasMarkers = false,
    required this.zoomPxPerSec,
    required this.followPlayhead,
    required this.snapEnabled,
    required this.rippleTrimMode,
    required this.editTool,
    required this.onSelectEditTool,
    required this.onSplit,
    required this.onDuplicate,
    required this.onDelete,
    required this.onRippleDelete,
    required this.onGroupSelected,
    required this.onUngroupSelected,
    required this.onAddMarker,
    required this.onPrevMarker,
    required this.onNextMarker,
    required this.onAddVideoTrack,
    required this.onAddAudioTrack,
    required this.onAddTextClip,
    required this.onToggleFollowPlayhead,
    required this.onToggleSnap,
    required this.onToggleRippleTrim,
    required this.onZoomChanged,
  });

  final AppStrings strings;
  final bool hasSelection;
  final bool canGroupSelection;
  final bool hasGroupedInSelection;
  final bool hasMarkers;
  final double zoomPxPerSec;
  final bool followPlayhead;
  final bool snapEnabled;
  final bool rippleTrimMode;
  final TimelineEditTool editTool;
  final ValueChanged<TimelineEditTool> onSelectEditTool;
  final VoidCallback onSplit;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final VoidCallback onRippleDelete;
  final VoidCallback onGroupSelected;
  final VoidCallback onUngroupSelected;
  final VoidCallback onAddMarker;
  final VoidCallback onPrevMarker;
  final VoidCallback onNextMarker;
  final VoidCallback onAddVideoTrack;
  final VoidCallback onAddAudioTrack;
  final VoidCallback onAddTextClip;
  final VoidCallback onToggleFollowPlayhead;
  final VoidCallback onToggleSnap;
  final VoidCallback onToggleRippleTrim;
  final ValueChanged<double> onZoomChanged;

  Widget _buildToolChip(
    BuildContext context, {
    required TimelineEditTool tool,
    required IconData icon,
    required String label,
    required String tooltip,
    required bool showLabel,
  }) {
    final c = VexumiColors.of(context);
    final active = editTool == tool;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(5),
        onTap: () => onSelectEditTool(tool),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: showLabel ? 7 : 5,
            vertical: 4,
          ),
          decoration: BoxDecoration(
            color: active ? c.primaryMuted : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active ? c.primary : Colors.transparent,
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: active ? c.primary : c.textSecondary,
              ),
              if (showLabel) ...[
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: active ? c.primary : c.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final isWide = constraints.maxWidth >= 900;
          final showExtendedToolbarBtns =
              !isWide || constraints.maxWidth >= 1120;
          final showToolLabels = constraints.maxWidth >= 1380;
          const compactDensity = VisualDensity(horizontal: -3, vertical: -3);
          final leadingActions = <Widget>[
            _buildToolChip(
              context,
              tool: TimelineEditTool.select,
              icon: FluentIcons.cursor_20_regular,
              label: strings.isRu ? 'Выбор' : 'Select',
              tooltip: strings.isRu
                  ? 'Инструмент выбора, перемещения и обычного/Ripple трима'
                  : 'Select, move, and trim clips',
              showLabel: showToolLabels,
            ),
            const SizedBox(width: 2),
            _buildToolChip(
              context,
              tool: TimelineEditTool.slip,
              icon: FluentIcons.arrow_bidirectional_left_right_20_regular,
              label: 'Slip',
              tooltip: strings.isRu
                  ? 'Slip Edit: сдвиг исходных кадров внутри клипа без изменения позиции и длины'
                  : 'Slip Edit: shift media source in/out without changing clip position or duration',
              showLabel: showToolLabels,
            ),
            const SizedBox(width: 2),
            _buildToolChip(
              context,
              tool: TimelineEditTool.slide,
              icon: FluentIcons.arrow_autofit_content_20_regular,
              label: 'Slide',
              tooltip: strings.isRu
                  ? 'Slide Edit: перемещение клипа между двумя соседними с подстройкой их границ'
                  : 'Slide Edit: move clip between two adjacent neighbors while adjusting their boundaries',
              showLabel: showToolLabels,
            ),
            const SizedBox(width: 2),
            _buildToolChip(
              context,
              tool: TimelineEditTool.roll,
              icon: FluentIcons.split_vertical_20_regular,
              label: 'Roll',
              tooltip: strings.isRu
                  ? 'Roll Edit: перемещение общей границы двух соседних клипов'
                  : 'Roll Edit: move shared cut boundary between two adjacent clips',
              showLabel: showToolLabels,
            ),
            const VerticalDivider(width: 10, indent: 8, endIndent: 8),
            IconButton(
              visualDensity: compactDensity,
              tooltip: '${strings.splitClip} (S)',
              icon: const Icon(FluentIcons.cut_20_regular, size: 17),
              onPressed: onSplit,
            ),
            IconButton(
              visualDensity: compactDensity,
              tooltip: '${strings.duplicateClip} (Ctrl+D)',
              icon: const Icon(FluentIcons.copy_20_regular, size: 17),
              onPressed: hasSelection ? onDuplicate : null,
            ),
            IconButton(
              visualDensity: compactDensity,
              tooltip: '${strings.deleteClip} (Del)',
              icon: Icon(
                FluentIcons.delete_20_regular,
                size: 17,
                color: hasSelection ? c.danger : null,
              ),
              onPressed: hasSelection ? onDelete : null,
            ),
            IconButton(
              visualDensity: compactDensity,
              tooltip: strings.isRu
                  ? 'Удалить со сдвигом (Ripple Delete, Shift+Del)'
                  : 'Ripple Delete (Shift+Del)',
              icon: Icon(
                FluentIcons.backspace_20_regular,
                size: 17,
                color: hasSelection ? c.warning : null,
              ),
              onPressed: hasSelection ? onRippleDelete : null,
            ),
            IconButton(
              visualDensity: compactDensity,
              tooltip: strings.isRu
                  ? 'Режим Ripple Trim (или удерживайте Shift при обрезке)'
                  : 'Ripple Trim mode (or hold Shift while trimming)',
              icon: Icon(
                FluentIcons.arrow_swap_20_regular,
                size: 17,
                color: rippleTrimMode ? c.primary : c.textMuted,
              ),
              onPressed: onToggleRippleTrim,
            ),
            IconButton(
              visualDensity: compactDensity,
              tooltip: strings.isRu
                  ? 'Магнитная привязка (${snapEnabled ? "Вкл" : "Выкл"})'
                  : 'Magnetic Snapping (${snapEnabled ? "On" : "Off"})',
              icon: Icon(
                FluentIcons.align_center_horizontal_20_regular,
                size: 17,
                color: snapEnabled ? c.primary : c.textMuted,
              ),
              onPressed: onToggleSnap,
            ),
            if (showExtendedToolbarBtns) ...[
              const VerticalDivider(width: 10, indent: 8, endIndent: 8),
              IconButton(
                visualDensity: compactDensity,
                tooltip: strings.isRu
                    ? 'Сгруппировать выделенные клипы (Ctrl+G)'
                    : 'Group Selected Clips (Ctrl+G)',
                icon: Icon(
                  FluentIcons.layer_20_regular,
                  size: 17,
                  color: canGroupSelection ? c.success : c.textMuted,
                ),
                onPressed: canGroupSelection ? onGroupSelected : null,
              ),
              IconButton(
                visualDensity: compactDensity,
                tooltip: strings.isRu
                    ? 'Разгруппировать клипы (Ctrl+Shift+G)'
                    : 'Ungroup Selected Clips (Ctrl+Shift+G)',
                icon: Icon(
                  FluentIcons.dismiss_square_20_regular,
                  size: 17,
                  color: hasGroupedInSelection ? c.success : c.textMuted,
                ),
                onPressed: hasGroupedInSelection ? onUngroupSelected : null,
              ),
              const VerticalDivider(width: 10, indent: 8, endIndent: 8),
              IconButton(
                visualDensity: compactDensity,
                tooltip: strings.isRu
                    ? 'Предыдущий маркер ([)'
                    : 'Previous Marker ([)',
                icon: const Icon(FluentIcons.chevron_left_20_regular, size: 16),
                onPressed: hasMarkers ? onPrevMarker : null,
              ),
              IconButton(
                visualDensity: compactDensity,
                tooltip: strings.isRu
                    ? 'Добавить маркер на плейхеде (M)'
                    : 'Add Marker at Playhead (M)',
                icon: Icon(
                  FluentIcons.flag_20_regular,
                  size: 16,
                  color: c.warning,
                ),
                onPressed: onAddMarker,
              ),
              IconButton(
                visualDensity: compactDensity,
                tooltip: strings.isRu
                    ? 'Следующий маркер (])'
                    : 'Next Marker (])',
                icon:
                    const Icon(FluentIcons.chevron_right_20_regular, size: 16),
                onPressed: hasMarkers ? onNextMarker : null,
              ),
            ],
            const VerticalDivider(width: 10, indent: 8, endIndent: 8),
            TextButton(
              onPressed: onAddVideoTrack,
              child: Text(strings.addVideoTrack,
                  style: const TextStyle(fontSize: 11.5)),
            ),
            TextButton(
              onPressed: onAddAudioTrack,
              child: Text(strings.addAudioTrack,
                  style: const TextStyle(fontSize: 11.5)),
            ),
            TextButton.icon(
              onPressed: onAddTextClip,
              icon: const Icon(FluentIcons.text_t_20_regular, size: 15),
              label: Text(strings.textTab,
                  style: const TextStyle(fontSize: 11.5)),
            ),
          ];

          final zoomControls = <Widget>[
            IconButton(
              visualDensity: compactDensity,
              tooltip: strings.isRu
                  ? 'Следовать за плейхедом при воспроизведении'
                  : 'Follow playhead during playback',
              icon: Icon(
                FluentIcons.arrow_autofit_width_20_regular,
                size: 17,
                color: followPlayhead ? c.primary : c.textMuted,
              ),
              onPressed: onToggleFollowPlayhead,
            ),
            IconButton(
              visualDensity: compactDensity,
              icon: const Icon(FluentIcons.zoom_out_20_regular, size: 17),
              onPressed: () => onZoomChanged(zoomPxPerSec * 0.8),
            ),
            SizedBox(
              width: 100,
              child: Slider(
                value: zoomPxPerSec.clamp(12.0, 600.0),
                min: 12.0,
                max: 600.0,
                onChanged: onZoomChanged,
              ),
            ),
            IconButton(
              visualDensity: compactDensity,
              icon: const Icon(FluentIcons.zoom_in_20_regular, size: 17),
              onPressed: () => onZoomChanged(zoomPxPerSec * 1.25),
            ),
          ];

          if (isWide) {
            return Row(
              children: [
                ...leadingActions,
                const Spacer(),
                ...zoomControls,
              ],
            );
          }

          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(mainAxisSize: MainAxisSize.min, children: leadingActions),
                  const SizedBox(width: 8),
                  Row(mainAxisSize: MainAxisSize.min, children: zoomControls),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _TrackDragData {
  const _TrackDragData(this.trackId);
  final String trackId;
}

class _TrackHeaderTile extends StatelessWidget {
  const _TrackHeaderTile({
    required this.track,
    required this.strings,
    required this.compact,
    required this.isSelected,
    required this.onSelect,
    required this.onReorder,
    required this.onDuplicate,
    required this.onDelete,
    required this.onToggleHidden,
    required this.onToggleMute,
    required this.onToggleLock,
  });

  final TimelineTrack track;
  final AppStrings strings;
  final bool compact;
  final bool isSelected;
  final VoidCallback onSelect;
  final ValueChanged<String> onReorder;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final VoidCallback onToggleHidden;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleLock;

  Future<void> _showMenu(BuildContext context, Offset globalPos) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPos & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        buildVexumiPopupMenuItem(
          value: 'duplicate',
          icon: FluentIcons.copy_20_regular,
          label: strings.isRu ? 'Дублировать дорожку' : 'Duplicate track',
        ),
        buildVexumiPopupMenuItem(
          value: 'delete',
          icon: FluentIcons.delete_20_regular,
          label: strings.isRu ? 'Удалить дорожку' : 'Delete track',
          isDanger: true,
          enabled: !track.locked,
        ),
      ],
    );
    switch (selected) {
      case 'duplicate':
        onDuplicate();
      case 'delete':
        onDelete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final icon = switch (track.kind) {
      TrackKind.video => FluentIcons.video_20_regular,
      TrackKind.audio => FluentIcons.speaker_2_20_regular,
      TrackKind.text => FluentIcons.text_t_20_regular,
    };

    final tile = Container(
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: isSelected ? c.secondary : c.border),
          bottom: BorderSide(color: c.borderSubtle),
        ),
      ),
      child: Material(
        color: isSelected ? c.primaryMuted : c.surfaceElevated,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            children: [
              DragTarget<_TrackDragData>(
                onWillAcceptWithDetails: (details) =>
                    details.data.trackId != track.id,
                onAcceptWithDetails: (details) => onReorder(details.data.trackId),
                builder: (ctx, candidate, _) => Draggable<_TrackDragData>(
                  data: _TrackDragData(track.id),
                  feedback: Material(
                    color: c.surfaceElevated,
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      child: Text(track.name,
                          style: TextStyle(fontSize: 11.5, color: c.textPrimary)),
                    ),
                  ),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 14,
                      color: candidate.isNotEmpty ? c.primary : c.textMuted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Icon(icon, size: 15, color: c.textSecondary),
              const SizedBox(width: 5),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onSelect,
                  onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
                  child: Text(
                    track.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight:
                          isSelected ? FontWeight.w700 : FontWeight.w400,
                      color: track.hidden ? c.textMuted : c.textPrimary,
                    ),
                  ),
                ),
              ),
              if (track.kind != TrackKind.audio)
                _MiniTrackBtn(
                  tooltip: strings.hideTrack,
                  icon: track.hidden
                      ? FluentIcons.eye_off_20_regular
                      : FluentIcons.eye_20_regular,
                  active: track.hidden,
                  onTap: onToggleHidden,
                ),
              if (track.kind != TrackKind.text)
                _MiniTrackBtn(
                  tooltip: strings.muteTrack,
                  icon: track.muted
                      ? FluentIcons.speaker_mute_20_regular
                      : FluentIcons.speaker_2_20_regular,
                  active: track.muted,
                  onTap: onToggleMute,
                ),
              if (!compact)
                _MiniTrackBtn(
                  tooltip: strings.lockTrack,
                  icon: track.locked
                      ? FluentIcons.lock_closed_20_regular
                      : FluentIcons.lock_open_20_regular,
                  active: track.locked,
                  onTap: onToggleLock,
                ),
            ],
          ),
        ),
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onSelect,
      onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
      child: tile,
    );
  }
}

class _MiniTrackBtn extends StatelessWidget {
  const _MiniTrackBtn({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(
            icon,
            size: 14,
            color: active ? c.warning : c.textMuted,
          ),
        ),
      ),
    );
  }
}

class _TrackLane extends ConsumerWidget {
  const _TrackLane({
    required this.track,
    required this.clips,
    required this.projectTracks,
    required this.currentTrackIdx,
    required this.trackHeight,
    required this.pxPerSec,
    required this.editTool,
    required this.strings,
    required this.assetsById,
    required this.clipGroupByGroupId,
    required this.resolveLinkedGroup,
    required this.selectedClipIds,
    required this.draggingClipId,
    required this.dragPreviewStartUs,
    required this.dragPreviewDurationUs,
    required this.dragPreviewByClip,
    required this.isHoverTargetTrack,
    this.mediaHoverStartUs,
    this.mediaHoverDurationUs,
    required this.onHoverMedia,
    required this.onLeaveMedia,
    required this.onDropMedia,
    required this.onDropTextPreset,
    required this.onTapEmptyLane,
    required this.onMarqueeStart,
    required this.onMarqueeUpdate,
    required this.onMarqueeEnd,
    required this.onSelectClip,
    required this.onSplitClip,
    required this.onDuplicateClip,
    required this.onDeleteClip,
    required this.onRippleDeleteClip,
    required this.onClipDragStart,
    required this.onClipMoveUpdate,
    required this.onClipMoveEnd,
    required this.onClipTrimUpdate,
    required this.onClipTrimEnd,
    this.independentAvTrimMode = false,
    required this.onToggleIndependentAvTrim,
  });

  final TimelineTrack track;
  final List<TimelineClip> clips;
  final List<TimelineTrack> projectTracks;
  final int currentTrackIdx;
  final double trackHeight;
  final double pxPerSec;
  final TimelineEditTool editTool;
  final AppStrings strings;
  final Map<String, MediaAsset> assetsById;
  final Map<String, List<TimelineClip>> clipGroupByGroupId;
  final List<TimelineClip> Function(TimelineClip clip) resolveLinkedGroup;
  final Set<String> selectedClipIds;
  final String? draggingClipId;
  final int? dragPreviewStartUs;
  final int? dragPreviewDurationUs;
  final Map<String, _ClipDragPreview> dragPreviewByClip;
  final bool isHoverTargetTrack;
  final int? mediaHoverStartUs;
  final int? mediaHoverDurationUs;
  final void Function(MediaAsset asset, double localDx) onHoverMedia;
  final VoidCallback onLeaveMedia;
  final void Function(MediaAsset asset, double localDx) onDropMedia;
  final void Function(String text, double localDx) onDropTextPreset;
  final void Function(double localDx) onTapEmptyLane;
  final ValueChanged<Offset> onMarqueeStart;
  final ValueChanged<Offset> onMarqueeUpdate;
  final VoidCallback onMarqueeEnd;
  final ValueChanged<String> onSelectClip;
  final ValueChanged<String> onSplitClip;
  final ValueChanged<String> onDuplicateClip;
  final ValueChanged<String> onDeleteClip;
  final ValueChanged<String> onRippleDeleteClip;
  final ValueChanged<TimelineClip> onClipDragStart;
  final void Function(TimelineClip clip, int newStartUs, int trackDelta)
      onClipMoveUpdate;
  final ValueChanged<TimelineClip> onClipMoveEnd;
  final void Function(
          TimelineClip clip, int newStartUs, int newDurationUs, bool isHeadTrim)
      onClipTrimUpdate;
  final void Function(
          TimelineClip clip, int newStartUs, int newDurUs, int newSrcInUs)
      onClipTrimEnd;
  final bool independentAvTrimMode;
  final VoidCallback onToggleIndependentAvTrim;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) {
        if (track.locked) return false;
        final data = details.data;
        if (data is MediaAsset) {
          return true;
        }
        if (data is String) {
          return track.kind == TrackKind.text || track.kind == TrackKind.video;
        }
        return false;
      },
      onMove: (details) {
        final box = context.findRenderObject() as RenderBox?;
        final localPos =
            box != null ? box.globalToLocal(details.offset) : Offset.zero;
        final data = details.data;
        if (data is MediaAsset) {
          onHoverMedia(data, math.max(0.0, localPos.dx));
        }
      },
      onLeave: (_) => onLeaveMedia(),
      onAcceptWithDetails: (details) {
        final box = context.findRenderObject() as RenderBox?;
        final localPos =
            box != null ? box.globalToLocal(details.offset) : Offset.zero;
        final data = details.data;
        if (data is MediaAsset) {
          onDropMedia(data, math.max(0.0, localPos.dx));
        } else if (data is String) {
          onDropTextPreset(data, math.max(0.0, localPos.dx));
        }
      },
      builder: (ctx, candidateData, _) {
        final isDropHover = candidateData.isNotEmpty || isHoverTargetTrack;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTapDown: (d) => onTapEmptyLane(d.localPosition.dx),
          onPanStart: (d) => onMarqueeStart(d.globalPosition),
          onPanUpdate: (d) => onMarqueeUpdate(d.globalPosition),
          onPanEnd: (_) => onMarqueeEnd(),
          onPanCancel: onMarqueeEnd,
          child: _ThemedTrackLaneBox(
            height: trackHeight,
            isDropHover: isDropHover,
            locked: track.locked,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (mediaHoverStartUs != null && mediaHoverDurationUs != null)
                  Positioned(
                    left: (mediaHoverStartUs! / 1000000.0) * pxPerSec,
                    top: 4,
                    width: math.max(
                      24.0,
                      (mediaHoverDurationUs! / 1000000.0) * pxPerSec,
                    ),
                    height: trackHeight - 8,
                    child: IgnorePointer(
                      child: Builder(
                        builder: (ctx) {
                          final c = VexumiColors.of(ctx);
                          return Container(
                            decoration: BoxDecoration(
                              color: c.primary.withValues(alpha: 0.28),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(color: c.primary, width: 1.5),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                for (final clip in clips)
                  Builder(
                    builder: (ctx) {
                      final linkedGroup = resolveLinkedGroup(clip);
                      final isLinked = linkedGroup.length > 1;
                      final isLinkedPartnerSelected = isLinked &&
                          linkedGroup.any((m) =>
                              m.id != clip.id &&
                              selectedClipIds.contains(m.id));
                      final gid = clip.groupId;
                      final clipGroup = (gid != null && gid.isNotEmpty)
                          ? (clipGroupByGroupId[gid] ?? <TimelineClip>[clip])
                          : <TimelineClip>[clip];
                      final isGrouped =
                          gid != null && gid.isNotEmpty && clipGroup.length > 1;
                      final isGroupPartnerSelected = isGrouped &&
                          clipGroup.any((m) =>
                              m.id != clip.id &&
                              selectedClipIds.contains(m.id));
                      final videoPart = linkedGroup
                          .where((m) => m.kind == ClipKind.video)
                          .firstOrNull;
                      final audioPart = linkedGroup
                          .where((m) => m.kind == ClipKind.audio)
                          .firstOrNull;
                      final hasJCut = videoPart != null &&
                          audioPart != null &&
                          audioPart.timelineStartUs <
                              videoPart.timelineStartUs - 1000;
                      final hasLCut = videoPart != null &&
                          audioPart != null &&
                          audioPart.timelineEndUs >
                              videoPart.timelineEndUs + 1000;

                      return _TimelineClipWidget(
                        key: ValueKey(clip.id),
                        clip: clip,
                        asset: clip.assetId != null
                            ? assetsById[clip.assetId!]
                            : null,
                        strings: strings,
                        trackLocked: track.locked,
                        trackHeight: trackHeight,
                        pxPerSec: pxPerSec,
                        editTool: editTool,
                        isSelected: selectedClipIds.contains(clip.id),
                        isLinked: isLinked,
                        isLinkedPartnerSelected: isLinkedPartnerSelected,
                        isGrouped: isGrouped,
                        isGroupPartnerSelected: isGroupPartnerSelected,
                        hasJCut: hasJCut,
                        hasLCut: hasLCut,
                        canLinkSelection: selectedClipIds.length >= 2,
                        canGroupSelection: selectedClipIds.length >= 2,
                        independentAvTrimMode: independentAvTrimMode,
                        overrideStartUs: dragPreviewByClip[clip.id]?.startUs ??
                            (clip.id == draggingClipId
                                ? dragPreviewStartUs
                                : null),
                        overrideDurationUs:
                            dragPreviewByClip[clip.id]?.durationUs ??
                                (clip.id == draggingClipId
                                    ? dragPreviewDurationUs
                                    : null),
                        overrideSourceInUs:
                            dragPreviewByClip[clip.id]?.sourceInUs,
                        previewTrackDelta:
                            dragPreviewByClip[clip.id]?.trackDelta ?? 0,
                        onSelect: () => onSelectClip(clip.id),
                        onSplit: () => onSplitClip(clip.id),
                        onVerticalStudio: () => showVerticalVideoStudio(context, ref, clip: clip),
                        onDuplicate: () => onDuplicateClip(clip.id),
                        onDelete: () => onDeleteClip(clip.id),
                        onRippleDelete: () => onRippleDeleteClip(clip.id),
                        onCopy: () => ref
                            .read(projectProvider.notifier)
                            .copySelectedClips(),
                        onCut: () => ref
                            .read(projectProvider.notifier)
                            .cutSelectedClips(),
                        onPaste: () => ref
                            .read(projectProvider.notifier)
                            .pasteClipsAtPlayhead(),
                        onMoveToPlayhead: () => ref
                            .read(projectProvider.notifier)
                            .moveSelectedClipsToPlayhead(),
                        onGroupSelected: () => ref
                            .read(projectProvider.notifier)
                            .groupSelectedClips(),
                        onUngroup: () => ref
                            .read(projectProvider.notifier)
                            .ungroupClips({clip.id, ...selectedClipIds}),
                        onSelectGroup: () => ref
                            .read(projectProvider.notifier)
                            .selectGroup(clipId: clip.id),
                        onLinkSelected: () => ref
                            .read(projectProvider.notifier)
                            .linkSelectedClips(),
                        onUnlink: () => ref
                            .read(projectProvider.notifier)
                            .unlinkClips({clip.id, ...selectedClipIds}),
                        onSelectLinked: () => ref
                            .read(projectProvider.notifier)
                            .selectLinkedClips(clipId: clip.id),
                        onToggleIndependentAvTrim: onToggleIndependentAvTrim,
                        onAlignLinkedAvBoundaries: () => ref
                            .read(projectProvider.notifier)
                            .alignLinkedAvBoundaries(clip.id),
                        onAddMarkerAtPlayhead: () =>
                            ref.read(projectProvider.notifier).addMarker(),
                        onDragStart: () => onClipDragStart(clip),
                        onMoveUpdate: (newStart, trackDelta) =>
                            onClipMoveUpdate(clip, newStart, trackDelta),
                        onMoveEnd: () => onClipMoveEnd(clip),
                        onTrimUpdate: (newStart, newDur, isHeadTrim) =>
                            onClipTrimUpdate(clip, newStart, newDur, isHeadTrim),
                        onTrimEnd: (newStart, newDur, newSrcIn) =>
                            onClipTrimEnd(clip, newStart, newDur, newSrcIn),
                      );
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _TimelineClipWidget extends StatefulWidget {
  const _TimelineClipWidget({
    super.key,
    required this.clip,
    required this.asset,
    required this.strings,
    required this.trackLocked,
    required this.trackHeight,
    required this.pxPerSec,
    this.editTool = TimelineEditTool.select,
    required this.isSelected,
    this.isLinked = false,
    this.isLinkedPartnerSelected = false,
    this.isGrouped = false,
    this.isGroupPartnerSelected = false,
    this.hasJCut = false,
    this.hasLCut = false,
    this.canLinkSelection = false,
    this.canGroupSelection = false,
    this.independentAvTrimMode = false,
    this.overrideStartUs,
    this.overrideDurationUs,
    this.overrideSourceInUs,
    this.previewTrackDelta = 0,
    required this.onSelect,
    required this.onSplit,
    required this.onVerticalStudio,
    required this.onDuplicate,
    required this.onDelete,
    required this.onRippleDelete,
    required this.onCopy,
    required this.onCut,
    required this.onPaste,
    required this.onMoveToPlayhead,
    required this.onGroupSelected,
    required this.onUngroup,
    required this.onSelectGroup,
    required this.onLinkSelected,
    required this.onUnlink,
    required this.onSelectLinked,
    required this.onToggleIndependentAvTrim,
    required this.onAlignLinkedAvBoundaries,
    required this.onAddMarkerAtPlayhead,
    required this.onDragStart,
    required this.onMoveUpdate,
    required this.onMoveEnd,
    required this.onTrimUpdate,
    required this.onTrimEnd,
  });

  final TimelineClip clip;
  final MediaAsset? asset;
  final AppStrings strings;
  final bool trackLocked;
  final double trackHeight;
  final double pxPerSec;
  final TimelineEditTool editTool;
  final bool isSelected;
  final bool isLinked;
  final bool isLinkedPartnerSelected;
  final bool isGrouped;
  final bool isGroupPartnerSelected;
  final bool hasJCut;
  final bool hasLCut;
  final bool canLinkSelection;
  final bool canGroupSelection;
  final bool independentAvTrimMode;
  final int? overrideStartUs;
  final int? overrideDurationUs;
  final int? overrideSourceInUs;
  final int previewTrackDelta;
  final VoidCallback onSelect;
  final VoidCallback onSplit;
  final VoidCallback onVerticalStudio;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final VoidCallback onRippleDelete;
  final VoidCallback onCopy;
  final VoidCallback onCut;
  final VoidCallback onPaste;
  final VoidCallback onMoveToPlayhead;
  final VoidCallback onGroupSelected;
  final VoidCallback onUngroup;
  final VoidCallback onSelectGroup;
  final VoidCallback onLinkSelected;
  final VoidCallback onUnlink;
  final VoidCallback onSelectLinked;
  final VoidCallback onToggleIndependentAvTrim;
  final VoidCallback onAlignLinkedAvBoundaries;
  final VoidCallback onAddMarkerAtPlayhead;
  final VoidCallback onDragStart;
  final void Function(int newStartUs, int trackDelta) onMoveUpdate;
  final VoidCallback onMoveEnd;
  final void Function(int newStartUs, int newDurationUs, bool isHeadTrim)
      onTrimUpdate;
  final void Function(int newStartUs, int newDurationUs, int newSourceInUs)
      onTrimEnd;

  @override
  State<_TimelineClipWidget> createState() => _TimelineClipWidgetState();
}

class _TimelineClipWidgetState extends State<_TimelineClipWidget> {
  double _accumDx = 0;
  double _accumDy = 0;
  int _startSnapshotUs = 0;
  int _durSnapshotUs = 0;
  int _srcInSnapshotUs = 0;
  String? _checkedThumbPath;
  File? _cachedThumbFile;
  bool _cachedThumbExists = false;

  void _syncThumbCache() {
    final path = widget.asset?.thumbnailPath;
    if (path == _checkedThumbPath) return;
    _checkedThumbPath = path;
    if (path == null || path.isEmpty) {
      _cachedThumbFile = null;
      _cachedThumbExists = false;
    } else {
      final f = File(path);
      _cachedThumbFile = f;
      _cachedThumbExists = f.existsSync();
    }
  }

  @override
  void initState() {
    super.initState();
    _syncThumbCache();
  }

  @override
  void didUpdateWidget(covariant _TimelineClipWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset?.thumbnailPath != widget.asset?.thumbnailPath) {
      _syncThumbCache();
    }
  }

  int get _effectiveStartUs =>
      widget.overrideStartUs ?? widget.clip.timelineStartUs;
  int get _effectiveDurUs =>
      widget.overrideDurationUs ?? widget.clip.durationUs;
  int get _effectiveSourceInUs =>
      widget.overrideSourceInUs ?? widget.clip.sourceInUs;

  Future<void> _showClipContextMenu(Offset globalPos) async {
    if (!widget.isSelected) widget.onSelect();
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final s = widget.strings;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPos & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (widget.clip.kind == ClipKind.video && widget.asset != null && !widget.asset!.isMissing)
          buildVexumiPopupMenuItem(
            value: 'vertical_studio',
            icon: FluentIcons.phone_20_regular,
            label: 'Vertical Video Studio',
          ),
        buildVexumiPopupMenuItem(
          value: 'copy',
          icon: FluentIcons.copy_20_regular,
          label: s.isRu ? 'Копировать' : 'Copy',
          shortcut: 'Ctrl+C',
        ),
        buildVexumiPopupMenuItem(
          value: 'cut',
          icon: FluentIcons.cut_20_regular,
          label: s.isRu ? 'Вырезать' : 'Cut',
          shortcut: 'Ctrl+X',
          enabled: !widget.trackLocked,
        ),
        buildVexumiPopupMenuItem(
          value: 'paste',
          icon: FluentIcons.clipboard_paste_20_regular,
          label: s.isRu ? 'Вставить у плейхеда' : 'Paste at playhead',
          shortcut: 'Ctrl+V',
        ),
        buildVexumiPopupMenuItem(
          value: 'move_selection',
          icon: FluentIcons.arrow_move_20_regular,
          label: s.isRu
              ? 'Переместить выделение к плейхеду'
              : 'Move selection to playhead',
          enabled: !widget.trackLocked,
        ),
        const PopupMenuDivider(),
        buildVexumiPopupMenuItem(
          value: 'split',
          icon: FluentIcons.cut_20_regular,
          label: s.splitClip,
          shortcut: 'S',
          enabled: !widget.trackLocked,
        ),
        buildVexumiPopupMenuItem(
          value: 'duplicate',
          icon: FluentIcons.copy_20_regular,
          label: s.duplicateClip,
          shortcut: 'Ctrl+D',
          enabled: !widget.trackLocked,
        ),
        buildVexumiPopupMenuItem(
          value: 'add_marker',
          icon: FluentIcons.flag_20_regular,
          label: s.isRu
              ? 'Добавить маркер на плейхеде'
              : 'Add Marker at Playhead',
          shortcut: 'M',
        ),
        const PopupMenuDivider(),
        buildVexumiPopupMenuItem(
          value: 'group_selected',
          icon: FluentIcons.layer_20_regular,
          label: s.isRu
              ? 'Сгруппировать клипы (Group)'
              : 'Group Selected Clips',
          shortcut: 'Ctrl+G',
          enabled: !widget.trackLocked && widget.canGroupSelection,
        ),
        buildVexumiPopupMenuItem(
          value: 'ungroup',
          icon: FluentIcons.dismiss_square_20_regular,
          label: s.isRu
              ? 'Разгруппировать клипы (Ungroup)'
              : 'Ungroup Selected Clips',
          shortcut: 'Ctrl+Shift+G',
          enabled: !widget.trackLocked && widget.isGrouped,
        ),
        buildVexumiPopupMenuItem(
          value: 'select_group',
          icon: FluentIcons.select_all_on_20_regular,
          label: s.isRu ? 'Выделить группу' : 'Select Group',
          enabled: widget.isGrouped,
        ),
        const PopupMenuDivider(),
        buildVexumiPopupMenuItem(
          value: 'link_selected',
          icon: FluentIcons.link_20_regular,
          label: s.isRu
              ? 'Связать выделенные клипы (Link A/V)'
              : 'Link Selected Clips',
          shortcut: 'Ctrl+L',
          enabled: !widget.trackLocked && widget.canLinkSelection,
        ),
        buildVexumiPopupMenuItem(
          value: 'unlink',
          icon: FluentIcons.link_dismiss_20_regular,
          label: s.isRu
              ? 'Разъединить связанные клипы (Unlink)'
              : 'Unlink Clips',
          shortcut: 'Ctrl+Shift+L',
          enabled: !widget.trackLocked && widget.isLinked,
        ),
        buildVexumiPopupMenuItem(
          value: 'select_linked',
          icon: FluentIcons.select_object_20_regular,
          label: s.isRu
              ? 'Выделить связанные клипы'
              : 'Select Linked Clips',
          enabled: widget.isLinked,
        ),
        buildVexumiPopupMenuItem(
          value: 'toggle_jl_mode',
          icon: FluentIcons.split_horizontal_20_regular,
          label: s.isRu
              ? '${widget.independentAvTrimMode ? "✓ " : ""}Независимая обрезка J/L Cut (или Alt)'
              : '${widget.independentAvTrimMode ? "✓ " : ""}Independent J/L Trim Mode (or Alt)',
          shortcut: 'Alt+Drag',
          enabled: !widget.trackLocked,
        ),
        if (widget.hasJCut || widget.hasLCut)
          buildVexumiPopupMenuItem(
            value: 'align_av_bounds',
            icon: FluentIcons.align_space_evenly_horizontal_20_regular,
            label: s.isRu
                ? 'Выровнять границы A/V (Сбросить J/L Cut)'
                : 'Align Linked A/V Boundaries',
            enabled: !widget.trackLocked,
          ),
        const PopupMenuDivider(),
        buildVexumiPopupMenuItem(
          value: 'delete',
          icon: FluentIcons.delete_20_regular,
          label: s.deleteClip,
          shortcut: 'Del',
          enabled: !widget.trackLocked,
          isDanger: true,
        ),
        buildVexumiPopupMenuItem(
          value: 'ripple_delete',
          icon: FluentIcons.backspace_20_regular,
          label: s.isRu
              ? 'Удалить со сдвигом (Ripple Delete)'
              : 'Ripple Delete',
          shortcut: 'Shift+Del',
          enabled: !widget.trackLocked,
          isDanger: true,
        ),
      ],
    );
    if (!mounted) return;
    switch (selected) {
      case 'vertical_studio':
        widget.onVerticalStudio();
      case 'copy':
        widget.onCopy();
      case 'cut':
        widget.onCut();
      case 'paste':
        widget.onPaste();
      case 'move_selection':
        widget.onMoveToPlayhead();
      case 'split':
        widget.onSplit();
      case 'duplicate':
        widget.onDuplicate();
      case 'add_marker':
        widget.onAddMarkerAtPlayhead();
      case 'group_selected':
        widget.onGroupSelected();
      case 'ungroup':
        widget.onUngroup();
      case 'select_group':
        widget.onSelectGroup();
      case 'link_selected':
        widget.onLinkSelected();
      case 'unlink':
        widget.onUnlink();
      case 'select_linked':
        widget.onSelectLinked();
      case 'toggle_jl_mode':
        widget.onToggleIndependentAvTrim();
      case 'align_av_bounds':
        widget.onAlignLinkedAvBoundaries();
      case 'delete':
        widget.onDelete();
      case 'ripple_delete':
        widget.onRippleDelete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final leftPx = (_effectiveStartUs / 1000000.0) * widget.pxPerSec;
    final widthPx =
        math.max(18.0, (_effectiveDurUs / 1000000.0) * widget.pxPerSec);
    final topPx = 4.0 + (widget.previewTrackDelta * widget.trackHeight);

    final thumbFile = _cachedThumbFile;
    final hasThumb = _cachedThumbExists && thumbFile != null;
    final peaks = widget.asset?.waveformPeaks ?? const [];
    final maxSrcUs = math.max(1, widget.clip.maxSourceDurationUs);
    final usedSrcUs = (_effectiveDurUs * widget.clip.speed).round();
    final effectiveSrcOutUs =
        math.min(widget.clip.maxSourceDurationUs, _effectiveSourceInUs + usedSrcUs);
    final showSlipOverlay = widget.overrideSourceInUs != null ||
        (widget.editTool == TimelineEditTool.slip && widget.isSelected);
    final bodyCursor = widget.trackLocked
        ? SystemMouseCursors.forbidden
        : switch (widget.editTool) {
            TimelineEditTool.select => SystemMouseCursors.grab,
            TimelineEditTool.slip => SystemMouseCursors.resizeLeftRight,
            TimelineEditTool.slide => SystemMouseCursors.resizeColumn,
            TimelineEditTool.roll => SystemMouseCursors.resizeLeftRight,
          };

    return Positioned(
      left: leftPx,
      top: topPx,
      width: widthPx,
      height: widget.trackHeight - 8,
      child: MouseRegion(
        cursor: bodyCursor,
        child: GestureDetector(
        onTap: widget.onSelect,
        onSecondaryTapUp: (d) => _showClipContextMenu(d.globalPosition),
        onPanStart: widget.trackLocked
            ? null
            : (_) {
                _accumDx = 0;
                _accumDy = 0;
                _startSnapshotUs = widget.clip.timelineStartUs;
                widget.onDragStart();
              },
        onPanUpdate: widget.trackLocked
            ? null
            : (d) {
                _accumDx += d.delta.dx;
                _accumDy += d.delta.dy;
                final deltaUs =
                    ((_accumDx / widget.pxPerSec) * 1000000.0).round();
                final newStart = widget.editTool == TimelineEditTool.select
                    ? math.max(0, _startSnapshotUs + deltaUs)
                    : (_startSnapshotUs + deltaUs);
                final trackDelta = (_accumDy / widget.trackHeight).round();
                widget.onMoveUpdate(newStart, trackDelta);
              },
        onPanEnd: widget.trackLocked ? null : (_) => widget.onMoveEnd(),
        onPanCancel: widget.trackLocked ? null : () => widget.onMoveEnd(),
        child: _ThemedClipFrame(
          clipKind: widget.clip.kind,
          isSelected: widget.isSelected,
          isGroupPartnerSelected: widget.isGroupPartnerSelected,
          isLinkedPartnerSelected: widget.isLinkedPartnerSelected,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (hasThumb && widthPx > 32)
                Opacity(
                  opacity: 0.42,
                  child: Image.file(
                    thumbFile,
                    fit: BoxFit.cover,
                    repeat: ImageRepeat.repeatX,
                  ),
                ),
              if (peaks.isNotEmpty && widthPx > 28)
                CustomPaint(
                  painter: _WaveformPainter(
                    peaks: peaks,
                    color: Colors.white.withValues(alpha: 0.55),
                    startRatio:
                        (_effectiveSourceInUs / maxSrcUs).clamp(0.0, 1.0),
                    spanRatio: (usedSrcUs / maxSrcUs).clamp(0.05, 1.0),
                  ),
                ),
              if (widthPx >= 28)
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: widthPx < 44 ? 4 : 9,
                    vertical: 3,
                  ),
                  child: Row(
                    children: [
                      if (widget.isGrouped && widthPx >= 42) ...[
                        const Icon(
                          FluentIcons.layer_20_regular,
                          size: 11,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 3),
                      ],
                      if (widget.isLinked && widthPx >= 52) ...[
                        const Icon(
                          FluentIcons.link_20_regular,
                          size: 11,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 3),
                      ],
                      Expanded(
                        child: Text(
                          widget.clip.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                            shadows: [
                              Shadow(color: Colors.black87, blurRadius: 3),
                            ],
                          ),
                        ),
                      ),
                      if (widget.isGrouped && widthPx > 86)
                        Container(
                          margin: const EdgeInsets.only(left: 4),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 1),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(3),
                          ),
                          child: const Text(
                            'GRP',
                            style: TextStyle(
                              fontSize: 8.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.tealAccent,
                            ),
                          ),
                        ),
                      if ((widget.hasJCut || widget.hasLCut) && widthPx > 66)
                        Container(
                          margin: const EdgeInsets.only(left: 4),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 1),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(3),
                          ),
                          child: Text(
                            widget.hasJCut && widget.hasLCut
                                ? 'J/L'
                                : (widget.hasJCut ? 'J-CUT' : 'L-CUT'),
                            style: const TextStyle(
                              fontSize: 8.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.amberAccent,
                            ),
                          ),
                        ),
                      if ((widget.clip.transitionIn.kind !=
                                  TransitionKind.none ||
                              widget.clip.transitionOut.kind !=
                                  TransitionKind.none) &&
                          widthPx > 60)
                        const Icon(FluentIcons.video_switch_20_regular,
                            size: 12, color: Colors.white70),
                    ],
                  ),
                ),
              if (widget.clip.transform.hasActiveKeyframes &&
                  !showSlipOverlay &&
                  widthPx >= 22)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 2,
                  height: 12,
                  child: IgnorePointer(
                    child: Builder(
                      builder: (ctx) => CustomPaint(
                        painter: _ClipKeyframesPainter(
                          offsetsUs: widget.clip.transform.allKeyframeOffsetsUs,
                          durationUs: _effectiveDurUs,
                          pxPerSec: widget.pxPerSec,
                          color: VexumiColors.of(ctx).warning,
                          isSelected: widget.isSelected,
                        ),
                      ),
                    ),
                  ),
                ),
              if (showSlipOverlay && widthPx > 64)
                Positioned(
                  left: 6,
                  right: 6,
                  bottom: 3,
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        'In ${formatShortDuration(_effectiveSourceInUs)} → Out ${formatShortDuration(effectiveSrcOutUs)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              if (!widget.trackLocked)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 9,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeLeftRight,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragStart: (_) {
                        widget.onSelect();
                        _accumDx = 0;
                        _startSnapshotUs = widget.clip.timelineStartUs;
                        _durSnapshotUs = widget.clip.durationUs;
                        _srcInSnapshotUs = widget.clip.sourceInUs;
                        widget.onDragStart();
                      },
                      onHorizontalDragUpdate: (d) {
                        _accumDx += d.delta.dx;
                        final deltaUs =
                            ((_accumDx / widget.pxPerSec) * 1000000.0).round();
                        final maxTrimRight = _durSnapshotUs - 80000;
                        var appliedDelta = math.min(deltaUs, maxTrimRight);
                        if (_startSnapshotUs + appliedDelta < 0) {
                          appliedDelta = -_startSnapshotUs;
                        }
                        if (widget.clip.kind == ClipKind.video ||
                            widget.clip.kind == ClipKind.audio) {
                          final minSrcDelta =
                              -(_srcInSnapshotUs / widget.clip.speed).round();
                          if (appliedDelta < minSrcDelta) {
                            appliedDelta = minSrcDelta;
                          }
                        }
                        widget.onTrimUpdate(
                          _startSnapshotUs + appliedDelta,
                          _durSnapshotUs - appliedDelta,
                          true,
                        );
                      },
                      onHorizontalDragEnd: (_) {
                        final newStart =
                            widget.overrideStartUs ?? _startSnapshotUs;
                        final newDur =
                            widget.overrideDurationUs ?? _durSnapshotUs;
                        final appliedDelta = (newStart != _startSnapshotUs)
                            ? (newStart - _startSnapshotUs)
                            : (_durSnapshotUs - newDur);
                        final srcDelta = (widget.clip.kind == ClipKind.video ||
                                widget.clip.kind == ClipKind.audio)
                            ? (appliedDelta * widget.clip.speed).round()
                            : 0;
                        widget.onTrimEnd(
                          newStart,
                          newDur,
                          math.max(0, _srcInSnapshotUs + srcDelta),
                        );
                      },
                      child: Container(
                        color: widget.isSelected
                            ? Colors.white.withValues(alpha: 0.45)
                            : Colors.transparent,
                      ),
                    ),
                  ),
                ),
              if (!widget.trackLocked)
                Positioned(
                  right: 0,
                  top: 0,
                  bottom: 0,
                  width: 9,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeLeftRight,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragStart: (_) {
                        widget.onSelect();
                        _accumDx = 0;
                        _startSnapshotUs = widget.clip.timelineStartUs;
                        _durSnapshotUs = widget.clip.durationUs;
                        _srcInSnapshotUs = widget.clip.sourceInUs;
                        widget.onDragStart();
                      },
                      onHorizontalDragUpdate: (d) {
                        _accumDx += d.delta.dx;
                        final deltaUs =
                            ((_accumDx / widget.pxPerSec) * 1000000.0).round();
                        var newDur = math.max(80000, _durSnapshotUs + deltaUs);
                        if (widget.clip.kind == ClipKind.video ||
                            widget.clip.kind == ClipKind.audio) {
                          final maxDur = ((widget.clip.maxSourceDurationUs -
                                      _srcInSnapshotUs) /
                                  widget.clip.speed)
                              .floor();
                          if (maxDur > 80000 && newDur > maxDur) {
                            newDur = maxDur;
                          }
                        }
                        widget.onTrimUpdate(_startSnapshotUs, newDur, false);
                      },
                      onHorizontalDragEnd: (_) {
                        final newDur =
                            widget.overrideDurationUs ?? _durSnapshotUs;
                        widget.onTrimEnd(
                          _startSnapshotUs,
                          newDur,
                          _srcInSnapshotUs,
                        );
                      },
                      child: Container(
                        color: widget.isSelected
                            ? Colors.white.withValues(alpha: 0.45)
                            : Colors.transparent,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

class _ThemedTimelineSurface extends StatelessWidget {
  const _ThemedTimelineSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: VexumiColors.of(context).surface,
      animationDuration: Duration.zero,
      child: child,
    );
  }
}

class _ThemedTrackLaneBox extends StatelessWidget {
  const _ThemedTrackLaneBox({
    required this.height,
    required this.isDropHover,
    required this.locked,
    required this.child,
  });

  final double height;
  final bool isDropHover;
  final bool locked;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: isDropHover
            ? c.primaryMuted
            : (locked ? c.trackLockedBg : c.background),
        border: Border(
          top: isDropHover
              ? BorderSide(color: c.primary, width: 1)
              : BorderSide.none,
          bottom: BorderSide(
            color: isDropHover ? c.primary : c.borderSubtle,
            width: 1,
          ),
        ),
      ),
      child: child,
    );
  }
}

class _ThemedClipFrame extends StatelessWidget {
  const _ThemedClipFrame({
    required this.clipKind,
    required this.isSelected,
    required this.isGroupPartnerSelected,
    required this.isLinkedPartnerSelected,
    required this.child,
  });

  final ClipKind clipKind;
  final bool isSelected;
  final bool isGroupPartnerSelected;
  final bool isLinkedPartnerSelected;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final baseColor = switch (clipKind) {
      ClipKind.video => c.videoClip,
      ClipKind.image => c.imageClip,
      ClipKind.audio => c.audioClip,
      ClipKind.text => c.textClip,
    };
    final partnerColor = isGroupPartnerSelected
        ? c.success
        : (isLinkedPartnerSelected ? c.secondary : null);
    return Container(
      decoration: BoxDecoration(
        color: baseColor.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(7),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: isSelected
              ? _kSelectionBlue
              : (partnerColor ?? baseColor.withValues(alpha: 0.95)),
          width: isSelected
              ? 2.5
              : ((isGroupPartnerSelected || isLinkedPartnerSelected)
                  ? 2.0
                  : 1.0),
        ),
        boxShadow: isSelected
            ? [
                BoxShadow(
                  color: _kSelectionBlue.withValues(alpha: 0.55),
                  blurRadius: 7,
                  spreadRadius: 1,
                ),
              ]
            : (isGroupPartnerSelected && partnerColor != null
                ? [
                    BoxShadow(
                      color: partnerColor.withValues(alpha: 0.42),
                      blurRadius: 5,
                      spreadRadius: 0.5,
                    ),
                  ]
                : null),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _TimeRulerPainter extends CustomPainter {
  _TimeRulerPainter({
    required this.pxPerSec,
    required this.visibleStartUs,
    required this.visibleEndUs,
    this.markers = const [],
    required this.palette,
    this.fontFamily,
  });

  final double pxPerSec;
  final int visibleStartUs;
  final int visibleEndUs;
  final List<TimelineMarker> markers;
  final VexumiPalette palette;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final leftPx = math.max(0.0, (visibleStartUs / 1000000.0) * pxPerSec);
    final rightPx =
        math.min(size.width, (visibleEndUs / 1000000.0) * pxPerSec);
    final bg = Paint()..color = palette.surfaceElevated;
    canvas.drawRect(
        Rect.fromLTRB(leftPx, 0, math.max(leftPx, rightPx), size.height), bg);

    final borderPaint = Paint()
      ..color = palette.border
      ..strokeWidth = 1;
    canvas.drawLine(Offset(leftPx, size.height - 0.5),
        Offset(math.max(leftPx, rightPx), size.height - 0.5), borderPaint);

    final stepsSec = [0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0];
    var stepSec = 60.0;
    for (final s in stepsSec) {
      if (s * pxPerSec >= 65.0) {
        stepSec = s;
        break;
      }
    }
    final stepUs = (stepSec * 1000000.0).round();
    final firstTickUs = (math.max(0, visibleStartUs) ~/ stepUs) * stepUs;

    final tickPaint = Paint()
      ..color = palette.textMuted
      ..strokeWidth = 1;
    final subTickPaint = Paint()
      ..color = palette.border
      ..strokeWidth = 1;
    final labelStyle = TextStyle(
      fontSize: 10,
      fontFamily: fontFamily,
      color: palette.textSecondary,
    );

    for (var tUs = firstTickUs; tUs <= visibleEndUs + stepUs; tUs += stepUs) {
      final x = (tUs / 1000000.0) * pxPerSec;
      if (x > size.width) break;
      canvas.drawLine(
          Offset(x, size.height - 12), Offset(x, size.height), tickPaint);

      final tp = TextPainter(
        text: TextSpan(
          text: formatShortDuration(tUs),
          style: labelStyle,
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(x + 4, 4));
      tp.dispose();

      final subStepPx = (stepSec * pxPerSec) / 5.0;
      for (var k = 1; k < 5; k++) {
        final sx = x + k * subStepPx;
        if (sx <= size.width) {
          canvas.drawLine(Offset(sx, size.height - 6), Offset(sx, size.height),
              subTickPaint);
        }
      }
    }

    for (final marker in markers) {
      if (marker.positionUs < visibleStartUs ||
          marker.positionUs > visibleEndUs) {
        continue;
      }
      final mx = (marker.positionUs / 1000000.0) * pxPerSec;
      if (mx < 0 || mx > size.width) continue;
      final mColor = Color(marker.colorValue);
      final stemPaint = Paint()
        ..color = mColor
        ..strokeWidth = 1.6;
      canvas.drawLine(
          Offset(mx, 2), Offset(mx, size.height), stemPaint);

      final diamond = Path()
        ..moveTo(mx, 2)
        ..lineTo(mx + 5, 7)
        ..lineTo(mx, 13)
        ..lineTo(mx - 5, 7)
        ..close();
      canvas.drawPath(diamond, Paint()..color = mColor);

      if (marker.label.isNotEmpty) {
        final labelText = marker.label.length > 16
            ? '${marker.label.substring(0, 15)}…'
            : marker.label;
        final labelPainter = TextPainter(
          text: TextSpan(
            text: labelText,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              fontFamily: fontFamily,
              color: Colors.black87,
            ),
          ),
          maxLines: 1,
          textDirection: TextDirection.ltr,
        )..layout();
        final pillRect = RRect.fromRectAndRadius(
          Rect.fromLTWH(
            mx + 6,
            2,
            labelPainter.width + 6,
            labelPainter.height + 2,
          ),
          const Radius.circular(3),
        );
        canvas.drawRRect(
          pillRect,
          Paint()..color = mColor.withValues(alpha: 0.92),
        );
        labelPainter.paint(canvas, Offset(mx + 9, 3));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TimeRulerPainter oldDelegate) {
    return oldDelegate.pxPerSec != pxPerSec ||
        oldDelegate.visibleStartUs != visibleStartUs ||
        oldDelegate.visibleEndUs != visibleEndUs ||
        !listEquals(oldDelegate.markers, markers) ||
        oldDelegate.palette.mode != palette.mode ||
        oldDelegate.fontFamily != fontFamily;
  }
}

class _PlayheadPainter extends CustomPainter {
  _PlayheadPainter({
    required this.playheadUs,
    required this.scrollController,
    required this.pxPerSec,
    required this.rulerHeight,
    required this.color,
  }) : super(repaint: Listenable.merge([playheadUs, scrollController]));

  final ValueListenable<int> playheadUs;
  final ScrollController scrollController;
  final double pxPerSec;
  final double rulerHeight;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scrollX =
        scrollController.hasClients ? scrollController.offset : 0.0;
    final x = (playheadUs.value / 1000000.0) * pxPerSec - scrollX;
    if (x < -10 || x > size.width + 10) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.8;
    canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);

    final headPath = Path()
      ..moveTo(x - 6, 0)
      ..lineTo(x + 6, 0)
      ..lineTo(x + 6, rulerHeight * 0.45)
      ..lineTo(x, rulerHeight * 0.72)
      ..lineTo(x - 6, rulerHeight * 0.45)
      ..close();
    canvas.drawPath(headPath, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _PlayheadPainter oldDelegate) =>
      oldDelegate.pxPerSec != pxPerSec ||
      oldDelegate.rulerHeight != rulerHeight ||
      oldDelegate.color != color ||
      oldDelegate.playheadUs != playheadUs ||
      oldDelegate.scrollController != scrollController;
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter({
    required this.peaks,
    required this.color,
    this.startRatio = 0.0,
    this.spanRatio = 1.0,
  });

  final List<double> peaks;
  final Color color;
  final double startRatio;
  final double spanRatio;

  @override
  void paint(Canvas canvas, Size size) {
    if (peaks.isEmpty || size.width <= 0 || size.height <= 0) return;
    final startIdx =
        (startRatio.clamp(0.0, 1.0) * (peaks.length - 1)).floor();
    final count =
        math.max(1, (spanRatio.clamp(0.05, 1.0) * peaks.length).round());
    final paint = Paint()
      ..color = color
      ..strokeWidth = math.max(1.0, size.width / count * 0.65);
    final midY = size.height * 0.62;
    final maxAmp = size.height * 0.34;
    for (var i = 0; i < count; i++) {
      final srcIdx = (startIdx + i).clamp(0, peaks.length - 1);
      final x = (i / count) * size.width;
      final h = peaks[srcIdx].clamp(0.03, 1.0) * maxAmp;
      canvas.drawLine(Offset(x, midY - h), Offset(x, midY + h), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) =>
      oldDelegate.peaks != peaks ||
      oldDelegate.startRatio != startRatio ||
      oldDelegate.spanRatio != spanRatio;
}

class _ClipKeyframesPainter extends CustomPainter {
  _ClipKeyframesPainter({
    required this.offsetsUs,
    required this.durationUs,
    required this.pxPerSec,
    required this.color,
    required this.isSelected,
  });

  final List<int> offsetsUs;
  final int durationUs;
  final double pxPerSec;
  final Color color;
  final bool isSelected;

  @override
  void paint(Canvas canvas, Size size) {
    if (offsetsUs.isEmpty || size.width <= 0 || size.height <= 0) return;
    final cy = size.height * 0.5;
    final r = isSelected ? 3.8 : 3.2;

    if (offsetsUs.length >= 2) {
      final firstX = ((offsetsUs.first / 1000000.0) * pxPerSec)
          .clamp(r + 2.0, math.max(r + 2.0, size.width - r - 2.0))
          .toDouble();
      final lastX = ((offsetsUs.last / 1000000.0) * pxPerSec)
          .clamp(r + 2.0, math.max(r + 2.0, size.width - r - 2.0))
          .toDouble();
      if (lastX > firstX) {
        final linePaint = Paint()
          ..color = color.withValues(alpha: 0.45)
          ..strokeWidth = 1.2;
        canvas.drawLine(Offset(firstX, cy), Offset(lastX, cy), linePaint);
      }
    }

    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.75)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    for (final offsetUs in offsetsUs) {
      if (offsetUs < 0 || offsetUs > durationUs) continue;
      final rawX = (offsetUs / 1000000.0) * pxPerSec;
      final x = rawX
          .clamp(r + 2.0, math.max(r + 2.0, size.width - r - 2.0))
          .toDouble();
      final diamond = Path()
        ..moveTo(x, cy - r)
        ..lineTo(x + r, cy)
        ..lineTo(x, cy + r)
        ..lineTo(x - r, cy)
        ..close();
      canvas.drawPath(diamond, fillPaint);
      canvas.drawPath(diamond, borderPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ClipKeyframesPainter oldDelegate) =>
      !listEquals(oldDelegate.offsetsUs, offsetsUs) ||
      oldDelegate.durationUs != durationUs ||
      oldDelegate.pxPerSec != pxPerSec ||
      oldDelegate.color != color ||
      oldDelegate.isSelected != isSelected;
}
