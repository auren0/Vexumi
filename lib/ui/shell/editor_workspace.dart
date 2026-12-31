import 'dart:math' as math;
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/l10n/app_localizations.dart';
import '../../core/theme/vexumi_theme.dart';
import '../../native/window_drop_service.dart';
import '../../state/playback_provider.dart';
import '../../state/project_provider.dart';
import '../../state/settings_provider.dart';
import '../widgets/ai/vexumi_ai_panel.dart';
import '../widgets/inspector/properties_panel.dart';
import '../widgets/left_panel/left_browser_panel.dart';
import '../widgets/preview/video_preview_pane.dart';
import '../widgets/timeline/timeline_panel.dart';
import '../widgets/top_toolbar.dart';

class EditorWorkspace extends ConsumerStatefulWidget {
  const EditorWorkspace({super.key});

  @override
  ConsumerState<EditorWorkspace> createState() => _EditorWorkspaceState();
}

class _EditorWorkspaceState extends ConsumerState<EditorWorkspace> {
  int _mobileBottomIndex = 0;
  WindowDropService? _windowDropService;

  // Live panel sizes while a splitter is being dragged. Persisting to the
  // settings provider on every pointer event rebuilds the whole workspace and
  // touches SQLite; we only commit once on drag end.
  double? _liveLeftPanelWidth;
  double? _liveRightPanelWidth;
  double? _liveTimelineHeight;

  @override
  void initState() {
    super.initState();
    _windowDropService = ref.read(windowDropProvider.notifier);
    _windowDropService?.addDropListener(_onExternalDrop);
    Future.microtask(() async {
      if (!mounted) return;
      await ref.read(projectProvider.notifier).initializeApp();
    });
  }

  Future<void> _onExternalDrop(List<String> files, Offset globalPos) async {
    if (!mounted || files.isEmpty) return;
    final windowSize = MediaQuery.sizeOf(context);
    final settings = ref.read(settingsProvider);
    final droppedOnTimeline = windowSize.height > 0 &&
        globalPos.dy >= (windowSize.height - settings.timelineHeight);

    await ref.read(projectProvider.notifier).handleExternalDroppedFiles(
          files,
          addToTimeline: droppedOnTimeline,
        );
  }

  @override
  void dispose() {
    _windowDropService?.removeDropListener(_onExternalDrop);
    super.dispose();
  }

  void _clearLiveSizeLater(VoidCallback clear) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(clear);
    });
  }

  bool _isEditingText() {
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final isCtrl = HardwareKeyboard.instance.isControlPressed;
    final isShift = HardwareKeyboard.instance.isShiftPressed;

    if (isCtrl && isShift && key == LogicalKeyboardKey.keyS) {
      TopToolbar.saveProjectFlow(ref, forceSaveAs: true);
      return KeyEventResult.handled;
    }

    if (isCtrl && key == LogicalKeyboardKey.keyS) {
      TopToolbar.saveProjectFlow(ref);
      return KeyEventResult.handled;
    }

    if (isCtrl && key == LogicalKeyboardKey.keyN) {
      ref.read(projectProvider.notifier).startDraftProject();
      return KeyEventResult.handled;
    }

    if (isCtrl && key == LogicalKeyboardKey.keyO) {
      TopToolbar.openProjectFlow(ref);
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.escape &&
        ref.read(projectProvider.notifier).isPreviewDragActive) {
      ref.read(projectProvider.notifier).cancelPreviewDrag();
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.escape &&
        ref.read(playbackProvider).isFullscreen) {
      ref.read(playbackProvider.notifier).toggleFullscreen();
      return KeyEventResult.handled;
    }

    if (_isEditingText()) {
      return KeyEventResult.ignored;
    }

    final frameDurUs = ref.read(projectProvider).project.fps.frameDurationUs;

    if (key == LogicalKeyboardKey.space) {
      ref.read(playbackProvider.notifier).togglePlayPause();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      ref.read(playbackProvider.notifier).stepFrame(-1, frameDurUs);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      ref.read(playbackProvider.notifier).stepFrame(1, frameDurUs);
      return KeyEventResult.handled;
    }
    if (isCtrl && isShift && key == LogicalKeyboardKey.keyZ) {
      if (ref.read(projectProvider.notifier).isPreviewDragActive) {
        return KeyEventResult.handled;
      }
      ref.read(projectProvider.notifier).redo();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyZ) {
      if (ref.read(projectProvider.notifier).isPreviewDragActive) {
        return KeyEventResult.handled;
      }
      ref.read(projectProvider.notifier).undo();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyY) {
      if (ref.read(projectProvider.notifier).isPreviewDragActive) {
        return KeyEventResult.handled;
      }
      ref.read(projectProvider.notifier).redo();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyB) {
      ref.read(projectProvider.notifier).splitClipAtPlayhead();
      return KeyEventResult.handled;
    }
    if (!isCtrl && key == LogicalKeyboardKey.keyS) {
      ref.read(projectProvider.notifier).splitClipAtPlayhead();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyA) {
      if (ref.read(playbackProvider).timelineFocused) {
        ref.read(projectProvider.notifier).selectAllTimelineClips();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyC) {
      if (ref.read(playbackProvider).hasClipSelection) {
        ref.read(projectProvider.notifier).copySelectedClips();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyX) {
      if (ref.read(playbackProvider).hasClipSelection) {
        ref.read(projectProvider.notifier).cutSelectedClips();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyV) {
      ref.read(projectProvider.notifier).pasteClipsAtPlayhead();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyD) {
      ref.read(projectProvider.notifier).duplicateSelectedClips();
      return KeyEventResult.handled;
    }
    if (isCtrl && isShift && key == LogicalKeyboardKey.keyL) {
      ref.read(projectProvider.notifier).unlinkSelectedClips();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyL) {
      ref.read(projectProvider.notifier).linkSelectedClips();
      return KeyEventResult.handled;
    }
    if (isCtrl && isShift && key == LogicalKeyboardKey.keyG) {
      ref.read(projectProvider.notifier).ungroupSelectedClips();
      return KeyEventResult.handled;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyG) {
      ref.read(projectProvider.notifier).groupSelectedClips();
      return KeyEventResult.handled;
    }
    if (!isCtrl && !isShift && key == LogicalKeyboardKey.keyM) {
      ref.read(projectProvider.notifier).addMarker();
      return KeyEventResult.handled;
    }
    if (!isCtrl && key == LogicalKeyboardKey.bracketLeft) {
      ref.read(projectProvider.notifier).seekToPreviousMarker();
      return KeyEventResult.handled;
    }
    if (!isCtrl && key == LogicalKeyboardKey.bracketRight) {
      ref.read(projectProvider.notifier).seekToNextMarker();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete ||
        (isShift && key == LogicalKeyboardKey.backspace)) {
      final selection = ref.read(playbackProvider);
      if (selection.hasClipSelection) {
        if (isShift) {
          ref.read(projectProvider.notifier).rippleDeleteSelectedClips();
        } else {
          ref.read(projectProvider.notifier).deleteSelectedClips();
        }
      } else if (selection.hasTrackSelection && !isShift) {
        _confirmDeleteSelectedTracks(selection.selectedTrackIds);
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  Future<void> _confirmDeleteSelectedTracks(Set<String> trackIds) async {
    final project = ref.read(projectProvider).project;
    final tracks = project.tracks.where((t) => trackIds.contains(t.id)).toList();
    if (tracks.isEmpty) return;
    final isRu = ref.read(settingsProvider).language == AppLanguage.ru;
    final hasClips = project.clips.any((c) => trackIds.contains(c.trackId));
    if (hasClips) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(isRu ? 'Удалить дорожки?' : 'Delete tracks?'),
          content: Text(
            isRu
                ? 'Выбранные дорожки содержат клипы. Они будут удалены вместе с дорожками.'
                : 'The selected tracks contain clips. They will be deleted with the tracks.',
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

  @override
  Widget build(BuildContext context) {
    final isFullscreen =
        ref.watch(playbackProvider.select((s) => s.isFullscreen));
    final layout = ref.watch(settingsProvider.select(
      (s) => (
        language: s.language,
        leftPanelWidth: s.leftPanelWidth,
        rightPanelWidth: s.rightPanelWidth,
        timelineHeight: s.timelineHeight,
        showAiPanel: s.showAiPanel,
      ),
    ));
    final s = AppStrings(layout.language);

    ref.listen<String?>(
      projectProvider.select((state) => state.errorBanner),
      (previous, next) {
        if (next == null || next == previous) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text(next)),
          );
        });
      },
    );

    return Focus(
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: Scaffold(
        body: _InstantDefaultTextStyle(
          child: SafeArea(
            child: LayoutBuilder(
            builder: (ctx, constraints) {
              if (isFullscreen) {
                return const VideoPreviewPane();
              }
              final isCompact = constraints.maxWidth < 900;
              return isCompact
                  ? _buildMobileTouchLayout(constraints, s)
                  : _buildDesktopLayout(
                      constraints,
                      leftPanelWidth: layout.leftPanelWidth,
                      rightPanelWidth: layout.rightPanelWidth,
                      timelineHeight: layout.timelineHeight,
                      showAiPanel: layout.showAiPanel,
                    );
            },
          ),
        ),
        ),
      ),
    );
  }

  Widget _buildDesktopLayout(
    BoxConstraints constraints, {
    required double leftPanelWidth,
    required double rightPanelWidth,
    required double timelineHeight,
    required bool showAiPanel,
  }) {
    const minLeftW = 200.0;
    const minRightW = 220.0;
    const minCenterW = 240.0;
    const handleThickness = 6.0;
    const minTimelineH = 160.0;
    const minTopRowH = 180.0;
    const toolbarH = 48.0;

    final maxTimelineH = math
        .max(
          minTimelineH,
          math.min(
            520.0,
            constraints.maxHeight - toolbarH - minTopRowH - handleThickness,
          ),
        )
        .toDouble();
    final timelineH = timelineHeight.clamp(minTimelineH, maxTimelineH);

    final maxTotalSideW = math.max(
      minLeftW + minRightW,
      constraints.maxWidth - minCenterW - (handleThickness * 2),
    );
    final maxSingleSideW =
        (constraints.maxWidth * 0.42).clamp(240.0, 500.0);

    var leftW = (_liveLeftPanelWidth ?? leftPanelWidth)
        .clamp(minLeftW, maxSingleSideW);
    var rightW = (_liveRightPanelWidth ?? rightPanelWidth)
        .clamp(minRightW, maxSingleSideW);

    if (leftW + rightW > maxTotalSideW) {
      final ratio = maxTotalSideW / (leftW + rightW);
      leftW = (leftW * ratio).clamp(minLeftW, maxSingleSideW);
      rightW =
          (maxTotalSideW - leftW).clamp(minRightW, maxSingleSideW);
    }
    final effectiveTimelineH = (_liveTimelineHeight ?? timelineH)
        .clamp(minTimelineH, maxTimelineH);

    final settingsNotifier = ref.read(settingsProvider.notifier);

    void dragLeft(double dx) {
      final current = _liveLeftPanelWidth ?? leftW;
      final maxAllowedLeft =
          math.min(maxSingleSideW, maxTotalSideW - rightW);
      setState(() {
        _liveLeftPanelWidth =
            (current + dx).clamp(minLeftW, maxAllowedLeft);
      });
    }

    void dragRight(double dx) {
      final current = _liveRightPanelWidth ?? rightW;
      final maxAllowedRight =
          math.min(maxSingleSideW, maxTotalSideW - leftW);
      setState(() {
        _liveRightPanelWidth =
            (current - dx).clamp(minRightW, maxAllowedRight);
      });
    }

    void dragTimeline(double dy) {
      final current = _liveTimelineHeight ?? effectiveTimelineH;
      setState(() {
        _liveTimelineHeight =
            (current - dy).clamp(minTimelineH, maxTimelineH);
      });
    }

    return Column(
      children: [
        const TopToolbar(isCompact: false),
        Expanded(
          child: Row(
            children: [
              SizedBox(
                width: leftW,
                child: const RepaintBoundary(
                  child: LeftBrowserPanel(),
                ),
              ),
              _VerticalResizeHandle(
                onDrag: dragLeft,
                onDragEnd: () {
                  final value = _liveLeftPanelWidth ?? leftW;
                  settingsNotifier.updatePanelSizes(
                    leftPanelWidth: value,
                    persist: true,
                  );
                  _clearLiveSizeLater(() => _liveLeftPanelWidth = null);
                },
                onReset: () {
                  setState(() => _liveLeftPanelWidth = null);
                  settingsNotifier.updatePanelSizes(
                    leftPanelWidth: SettingsState.defaultLeftPanelWidth,
                    persist: true,
                  );
                },
              ),
              const Expanded(
                child: RepaintBoundary(child: VideoPreviewPane()),
              ),
              _VerticalResizeHandle(
                onDrag: dragRight,
                onDragEnd: () {
                  final value = _liveRightPanelWidth ?? rightW;
                  settingsNotifier.updatePanelSizes(
                    rightPanelWidth: value,
                    persist: true,
                  );
                  _clearLiveSizeLater(() => _liveRightPanelWidth = null);
                },
                onReset: () {
                  setState(() => _liveRightPanelWidth = null);
                  settingsNotifier.updatePanelSizes(
                    rightPanelWidth: SettingsState.defaultRightPanelWidth,
                    persist: true,
                  );
                },
              ),
              SizedBox(
                width: rightW,
                child: RepaintBoundary(
                  child: _RightWorkspacePanel(
                    showAi: showAiPanel,
                    onSelectTab: (showAi) =>
                        settingsNotifier.setShowAiPanel(showAi),
                  ),
                ),
              ),
            ],
          ),
        ),
        _HorizontalResizeHandle(
          onDrag: dragTimeline,
          onDragEnd: () {
            final value = _liveTimelineHeight ?? effectiveTimelineH;
            settingsNotifier.updatePanelSizes(
              timelineHeight: value,
              persist: true,
            );
            _clearLiveSizeLater(() => _liveTimelineHeight = null);
          },
          onReset: () {
            setState(() => _liveTimelineHeight = null);
            settingsNotifier.updatePanelSizes(
              timelineHeight: SettingsState.defaultTimelineHeight,
              persist: true,
            );
          },
        ),
        SizedBox(
          height: effectiveTimelineH,
          child: const RepaintBoundary(
            child: TimelinePanel(isCompact: false),
          ),
        ),
      ],
    );
  }

  Widget _buildMobileTouchLayout(
      BoxConstraints constraints, AppStrings s) {
    final c = VexumiColors.of(context);
    final aiOff = ref.watch(settingsProvider.select((v) => v.aiDisabled));
    // The AI tab (3) is gone while AI is off.
    final bottomIndex = aiOff && _mobileBottomIndex == 3
        ? 0
        : _mobileBottomIndex;
    return Column(
      children: [
        const TopToolbar(isCompact: true),
        const SizedBox(
          height: 230,
          child: VideoPreviewPane(),
        ),
        Expanded(
          child: switch (bottomIndex) {
            0 => const TimelinePanel(isCompact: true),
            1 => const LeftBrowserPanel(),
            2 => const PropertiesPanel(),
            _ => const VexumiAiPanel(),
          },
        ),
        NavigationBar(
          height: 58,
          backgroundColor: c.surface,
          selectedIndex: bottomIndex,
          onDestinationSelected: (i) =>
              setState(() => _mobileBottomIndex = i),
          destinations: [
            NavigationDestination(
              icon: const Icon(FluentIcons.video_clip_20_regular),
              selectedIcon: const Icon(FluentIcons.video_clip_20_filled),
              label: s.isRu ? 'Таймлайн' : 'Timeline',
            ),
            NavigationDestination(
              icon: const Icon(FluentIcons.folder_20_regular),
              selectedIcon: const Icon(FluentIcons.folder_20_filled),
              label: s.mediaTab,
            ),
            NavigationDestination(
              icon: const Icon(FluentIcons.options_20_regular),
              selectedIcon: const Icon(FluentIcons.options_20_filled),
              label: s.inspector,
            ),
            if (!aiOff)
              const NavigationDestination(
                icon: Icon(FluentIcons.sparkle_20_regular),
                selectedIcon: Icon(FluentIcons.sparkle_20_filled),
                label: 'Vexumi AI',
              ),
          ],
        ),
      ],
    );
  }
}

class _InstantDefaultTextStyle extends StatelessWidget {
  const _InstantDefaultTextStyle({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium;
    if (style == null) return child;
    return DefaultTextStyle(style: style, child: child);
  }
}

class _VerticalResizeHandle extends StatefulWidget {
  const _VerticalResizeHandle({
    required this.onDrag,
    required this.onDragEnd,
    required this.onReset,
  });

  final ValueChanged<double> onDrag;
  final VoidCallback onDragEnd;
  final VoidCallback onReset;

  @override
  State<_VerticalResizeHandle> createState() => _VerticalResizeHandleState();
}

class _VerticalResizeHandleState extends State<_VerticalResizeHandle> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final active = _hovered || _dragging;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: widget.onReset,
        onHorizontalDragStart: (_) => setState(() => _dragging = true),
        onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
        onHorizontalDragEnd: (_) {
          setState(() => _dragging = false);
          widget.onDragEnd();
        },
        onHorizontalDragCancel: () {
          setState(() => _dragging = false);
          widget.onDragEnd();
        },
        child: SizedBox(
          width: 6,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: active ? 3 : 1,
              color: active ? c.primary : c.border,
            ),
          ),
        ),
      ),
    );
  }
}

class _HorizontalResizeHandle extends StatefulWidget {
  const _HorizontalResizeHandle({
    required this.onDrag,
    required this.onDragEnd,
    required this.onReset,
  });

  final ValueChanged<double> onDrag;
  final VoidCallback onDragEnd;
  final VoidCallback onReset;

  @override
  State<_HorizontalResizeHandle> createState() =>
      _HorizontalResizeHandleState();
}

class _HorizontalResizeHandleState extends State<_HorizontalResizeHandle> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final active = _hovered || _dragging;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpDown,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: widget.onReset,
        onVerticalDragStart: (_) => setState(() => _dragging = true),
        onVerticalDragUpdate: (d) => widget.onDrag(d.delta.dy),
        onVerticalDragEnd: (_) {
          setState(() => _dragging = false);
          widget.onDragEnd();
        },
        onVerticalDragCancel: () {
          setState(() => _dragging = false);
          widget.onDragEnd();
        },
        child: SizedBox(
          height: 6,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              height: active ? 3 : 1,
              color: active ? c.primary : c.border,
            ),
          ),
        ),
      ),
    );
  }
}

class _RightWorkspacePanel extends ConsumerWidget {
  const _RightWorkspacePanel({
    required this.showAi,
    required this.onSelectTab,
  });

  final bool showAi;
  final ValueChanged<bool> onSelectTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final panelSettings = ref.watch(settingsProvider.select(
      (v) => (language: v.language, aiDisabled: v.aiDisabled),
    ));
    final s = AppStrings(panelSettings.language);
    final c = VexumiColors.of(context);

    final aiOff = panelSettings.aiDisabled;
    final showAi = this.showAi && !aiOff;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 36,
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: c.border),
              bottom: BorderSide(color: c.borderSubtle),
            ),
          ),
          child: Material(
            color: c.surface,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Material(
                      color: !showAi ? c.primaryMuted : Colors.transparent,
                      borderRadius: BorderRadius.circular(5),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(5),
                        hoverColor: !showAi
                            ? c.selectedMutedHoverOverlay
                            : c.hoverOverlay,
                        highlightColor: !showAi
                            ? c.selectedMutedPressedOverlay
                            : c.pressedOverlay,
                        onTap: () => onSelectTab(false),
                        child: Container(
                          alignment: Alignment.center,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                FluentIcons.options_16_regular,
                                size: 14,
                                color: !showAi ? c.primary : c.textSecondary,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                s.inspector,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: !showAi
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color:
                                      !showAi ? c.textPrimary : c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (!aiOff) const SizedBox(width: 4),
                  if (!aiOff) Expanded(
                    child: Material(
                      color: showAi ? c.primaryMuted : Colors.transparent,
                      borderRadius: BorderRadius.circular(5),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(5),
                        hoverColor: showAi
                            ? c.selectedMutedHoverOverlay
                            : c.hoverOverlay,
                        highlightColor: showAi
                            ? c.selectedMutedPressedOverlay
                            : c.pressedOverlay,
                        onTap: () => onSelectTab(true),
                        child: Container(
                          alignment: Alignment.center,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                FluentIcons.sparkle_16_filled,
                                size: 14,
                                color: showAi ? c.primary : c.textSecondary,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                'Vexumi AI',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: showAi
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color:
                                      showAi ? c.textPrimary : c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Expanded(
          child: showAi ? const VexumiAiPanel() : const PropertiesPanel(),
        ),
      ],
    );
  }
}
