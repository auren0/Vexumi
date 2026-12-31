import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../shell/settings_screen.dart';
import 'common/vexumi_menu_item.dart';
import 'dialogs/export_dialog.dart';
import 'dialogs/project_settings_dialog.dart';
import 'dialogs/publishing_center_dialog.dart';
import 'dialogs/recent_projects_dialog.dart';
import 'dialogs/twitch_clips_dialog.dart';
import 'dialogs/vertical_video_studio.dart';

class TopToolbar extends ConsumerWidget {
  const TopToolbar({super.key, required this.isCompact});

  final bool isCompact;

  static Future<void> openProjectFlow(WidgetRef ref) async {
    final context = ref.context;
    final notifier = ref.read(projectProvider.notifier);
    final session = notifier.sessionToken;
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Vexumi Project', extensions: ['vxproj', 'json']),
      ],
    );
    if (file != null && context.mounted && notifier.sessionToken == session) {
      await notifier.openProject(file.path);
    }
  }

  static Future<void> saveProjectFlow(
    WidgetRef ref, {
    bool forceSaveAs = false,
  }) async {
    final projState = ref.read(projectProvider);
    if (!forceSaveAs && projState.project.filePath != null) {
      await ref.read(projectProvider.notifier).saveProject();
      return;
    }
    final notifier = ref.read(projectProvider.notifier);
    final token = notifier.sessionToken;
    final context = ref.context;
    final suggested = '${projState.project.name}.vxproj';
    final loc = await getSaveLocation(
      suggestedName: suggested,
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Vexumi Project', extensions: ['vxproj']),
      ],
    );
    if (loc != null && context.mounted) {
      var target = loc.path;
      if (p.extension(target).isEmpty) target = '$target.vxproj';
      await notifier.saveProject(saveAsPath: target, expectedSession: token);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final projState = ref.watch(projectProvider.select(
        ref.read(projectProvider.notifier).settledState));
    final settings = ref.watch(settingsProvider.select(
      (s) => (
        language: s.language,
        autosaveEnabled: s.autosaveEnabled,
        aiDisabled: s.aiDisabled,
        showAiPanel: s.showAiPanel,
        snapEnabled: s.snapEnabled,
        useProxyPlayback: s.useProxyPlayback,
        showProfiler: s.showProfiler,
      ),
    ));
    final s = AppStrings(settings.language);
    final proj = projState.project;
    final autosave = !settings.autosaveEnabled ? s.autosaveOff
        : switch (projState.autosaveStatus) {
            AutosaveStatus.idle => s.autosave,
            AutosaveStatus.waiting => s.autosaveWaiting,
            AutosaveStatus.writing => s.autosaveWriting,
            AutosaveStatus.saved => s.autosaveSaved,
            AutosaveStatus.draft => s.autosaveDraft,
            AutosaveStatus.failed => s.autosaveFailed,
          };
    final lastAuto = projState.lastAutosaveAt;
    final lastTime = lastAuto == null ? '' : ' · ${TimeOfDay.fromDateTime(lastAuto).format(context)}';
    final c = VexumiColors.of(context);
    final windowWidth = MediaQuery.sizeOf(context).width;
    // Keep the right-hand action group anchored to the right edge and move
    // lower-priority actions into the overflow menu on narrower windows so
    // the toolbar can never overflow.
    final showAiButton = !isCompact && windowWidth >= 1000;
    final showUtilityIcons = !isCompact && windowWidth >= 1120;
    final showLanguage = !isCompact && windowWidth >= 1180;
    final showPublish = !isCompact && windowWidth >= 1260;
    final showVerticalStudio = !isCompact && windowWidth >= 1360;

    return Material(
      color: c.surface,
      animationDuration: Duration.zero,
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: c.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  IconButton(
                    tooltip: s.backToMainMenu,
                    icon: Icon(
                      FluentIcons.arrow_left_20_regular,
                      size: 19,
                      color: c.textPrimary,
                    ),
                    onPressed: () =>
                        ref.read(projectProvider.notifier).returnToMainMenu(),
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      hoverColor: c.hoverOverlay,
                      highlightColor: c.pressedOverlay,
                      onTap: () {
                        showDialog(
                          context: context,
                          builder: (_) => const ProjectSettingsDialog(),
                        );
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                proj.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Tooltip(
                              message: projState.isDirty
                                  ? s.unsavedIndicator
                                  : s.savedIndicator,
                              child: Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color:
                                      projState.isDirty ? c.warning : c.success,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Tooltip(
                              message: '$autosave$lastTime',
                              child: Icon(
                                projState.autosaveStatus == AutosaveStatus.failed
                                    ? Icons.error_outline
                                    : settings.autosaveEnabled
                                        ? Icons.history
                                        : Icons.pause_circle_outline,
                                semanticLabel: '$autosave$lastTime',
                                size: 15,
                                color: projState.autosaveStatus == AutosaveStatus.failed
                                    ? c.warning : c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (!isCompact) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: c.surfaceElevated,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: c.borderSubtle),
                      ),
                      child: Text(
                        '${proj.width}×${proj.height} • ${proj.fps.label}',
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 6),
                  PopupMenuButton<String>(
                    tooltip: s.projectSettings,
                    icon: const Icon(FluentIcons.more_horizontal_20_regular,
                        size: 19),
                    onSelected: (val) async {
                      switch (val) {
                        case 'new':
                          await ref.read(projectProvider.notifier).startDraftProject();
                        case 'open':
                          await openProjectFlow(ref);
                        case 'save':
                          await saveProjectFlow(ref);
                        case 'save_as':
                          await saveProjectFlow(ref, forceSaveAs: true);
                        case 'recent':
                          if (context.mounted) {
                            showDialog(
                              context: context,
                              builder: (_) => const RecentProjectsDialog(),
                            );
                          }
                        case 'settings':
                          if (context.mounted) {
                            showDialog(
                              context: context,
                              builder: (_) => const ProjectSettingsDialog(),
                            );
                          }
                        case 'reset_layout':
                          ref.read(settingsProvider.notifier).resetPanelSizes();
                        case 'ai':
                          ref.read(settingsProvider.notifier).toggleAiPanel();
                        case 'vertical_studio':
                          await showVerticalVideoStudio(context, ref);
                        case 'snap':
                          ref.read(settingsProvider.notifier).toggleSnap();
                        case 'proxy':
                          ref
                              .read(settingsProvider.notifier)
                              .toggleProxyPlayback();
                          ref.read(projectProvider.notifier).resyncEngine();
                        case 'profiler':
                          ref.read(settingsProvider.notifier).toggleProfiler();
                        case 'publish':
                          if (context.mounted) {
                            showDialog(
                              context: context,
                              builder: (_) => const PublishingCenterDialog(),
                            );
                          }
                        case 'language':
                          final next = settings.language == AppLanguage.ru
                              ? AppLanguage.en
                              : AppLanguage.ru;
                          ref.read(settingsProvider.notifier).setLanguage(next);
                        case 'app_settings':
                          if (context.mounted) {
                            showDialog(
                              context: context,
                              builder: (_) => const SettingsDialog(),
                            );
                          }
                        case 'main_menu':
                          await ref
                              .read(projectProvider.notifier)
                              .returnToMainMenu();
                      }
                    },
                    itemBuilder: (_) => [
                      buildVexumiPopupMenuItem(
                        value: 'new',
                        icon: FluentIcons.add_20_regular,
                        label: s.newProject,
                        shortcut: 'Ctrl+N',
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'open',
                        icon: FluentIcons.folder_open_20_regular,
                        label: s.openProject,
                        shortcut: 'Ctrl+O',
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'save',
                        icon: FluentIcons.save_20_regular,
                        label: s.saveProject,
                        shortcut: 'Ctrl+S',
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'save_as',
                        icon: FluentIcons.save_copy_20_regular,
                        label: s.saveAsProject,
                        shortcut: 'Ctrl+Shift+S',
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'recent',
                        icon: FluentIcons.history_20_regular,
                        label: s.recentProjects,
                      ),
                      const PopupMenuDivider(),
                      buildVexumiPopupMenuItem(
                        value: 'settings',
                        icon: FluentIcons.options_20_regular,
                        label: s.projectSettings,
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'reset_layout',
                        icon: FluentIcons.arrow_reset_20_regular,
                        label: s.resetLayoutButton,
                      ),
                      const PopupMenuDivider(),
                      if (!settings.aiDisabled)
                        buildVexumiPopupMenuItem(
                          value: 'ai',
                          icon: FluentIcons.sparkle_16_filled,
                          label: s.vexumiAiTitle,
                        ),
                      if (!showVerticalStudio)
                        buildVexumiPopupMenuItem(
                          value: 'vertical_studio',
                          icon: FluentIcons.phone_20_regular,
                          label: 'Vertical Video Studio',
                        ),
                      buildVexumiPopupMenuItem(
                        value: 'snap',
                        icon: FluentIcons.ruler_20_regular,
                        label: s.snap,
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'proxy',
                        icon: FluentIcons.arrow_swap_20_regular,
                        label: s.proxyMode,
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'profiler',
                        icon: FluentIcons.top_speed_20_regular,
                        label: s.profiler,
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'publish',
                        icon: FluentIcons.cloud_arrow_up_20_regular,
                        label: s.publishButton,
                      ),
                      buildVexumiPopupMenuItem(
                        value: 'language',
                        icon: FluentIcons.local_language_20_regular,
                        label: settings.language == AppLanguage.ru
                            ? 'English'
                            : 'Русский',
                      ),
                      const PopupMenuDivider(),
                      buildVexumiPopupMenuItem(
                        value: 'app_settings',
                        icon: FluentIcons.settings_20_regular,
                        label: s.appSettings,
                      ),
                      const PopupMenuDivider(),
                      buildVexumiPopupMenuItem(
                        value: 'main_menu',
                        icon: FluentIcons.home_20_regular,
                        label: s.backToMainMenu,
                      ),
                    ],
                  ),
                  if (!isCompact)
                    IconButton(
                      tooltip: '${s.saveProject} (Ctrl+S)',
                      icon: const Icon(FluentIcons.save_20_regular, size: 18),
                      onPressed: () => saveProjectFlow(ref),
                    ),
                  IconButton(
                    tooltip: '${s.undo} (Ctrl+Z)',
                    icon:
                        const Icon(FluentIcons.arrow_undo_20_regular, size: 18),
                    onPressed: projState.canUndo
                        ? () => ref.read(projectProvider.notifier).undo()
                        : null,
                  ),
                  IconButton(
                    tooltip: '${s.redo} (Ctrl+Y)',
                    icon:
                        const Icon(FluentIcons.arrow_redo_20_regular, size: 18),
                    onPressed: projState.canRedo
                        ? () => ref.read(projectProvider.notifier).redo()
                        : null,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (showAiButton && !settings.aiDisabled)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Tooltip(
                  message: s.vexumiAiTitle,
                  child: Material(
                    color: settings.showAiPanel
                        ? c.primaryMuted
                        : Colors.transparent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                      side: BorderSide(
                        color:
                            settings.showAiPanel ? c.primary : c.borderSubtle,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      hoverColor: settings.showAiPanel
                          ? c.selectedMutedHoverOverlay
                          : c.hoverOverlay,
                      highlightColor: settings.showAiPanel
                          ? c.selectedMutedPressedOverlay
                          : c.pressedOverlay,
                      onTap: () =>
                          ref.read(settingsProvider.notifier).toggleAiPanel(),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              FluentIcons.sparkle_16_filled,
                              size: 14,
                              color: settings.showAiPanel
                                  ? c.primary
                                  : c.textSecondary,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              'Vexumi AI',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: settings.showAiPanel
                                    ? c.primary
                                    : c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (showUtilityIcons && !settings.aiDisabled)
              IconButton(
                tooltip: s.twitchClipsButton,
                icon: Icon(
                  FluentIcons.live_20_regular,
                  size: 18,
                  color: c.textSecondary,
                ),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (_) => const TwitchClipsDialog(),
                  );
                },
              ),
            if (showUtilityIcons)
              IconButton(
                tooltip: s.snap,
                icon: Icon(
                  FluentIcons.ruler_20_regular,
                  size: 18,
                  color: settings.snapEnabled ? c.primary : c.textMuted,
                ),
                onPressed: () => ref.read(settingsProvider.notifier).toggleSnap(),
              ),
            if (showUtilityIcons)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Tooltip(
                  message: s.proxyMode,
                  child: Material(
                    color: settings.useProxyPlayback
                        ? c.primaryMuted
                        : Colors.transparent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                      side: BorderSide(
                        color: settings.useProxyPlayback
                            ? c.primary
                            : c.borderSubtle,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      hoverColor: settings.useProxyPlayback
                          ? c.selectedMutedHoverOverlay
                          : c.hoverOverlay,
                      highlightColor: settings.useProxyPlayback
                          ? c.selectedMutedPressedOverlay
                          : c.pressedOverlay,
                      onTap: () async {
                        ref
                            .read(settingsProvider.notifier)
                            .toggleProxyPlayback();
                        final nextUse =
                            ref.read(settingsProvider).useProxyPlayback;
                        final projN = ref.read(projectProvider.notifier);
                        projN.resyncEngine();
                        if (nextUse) {
                          await projN.generateMissingProxies();
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 4),
                        child: Text(
                          'PXY',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: settings.useProxyPlayback
                                ? c.primary
                                : c.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (showUtilityIcons)
              IconButton(
                tooltip: s.profiler,
                icon: Icon(
                  FluentIcons.top_speed_20_regular,
                  size: 18,
                  color: settings.showProfiler ? c.primary : c.textMuted,
                ),
                onPressed: () =>
                    ref.read(settingsProvider.notifier).toggleProfiler(),
              ),
            if (showUtilityIcons)
              IconButton(
                tooltip: s.appSettings,
                icon: const Icon(FluentIcons.settings_20_regular, size: 18),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (_) => const SettingsDialog(),
                  );
                },
              ),
            if (showLanguage)
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(36, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 7),
                ),
                onPressed: () {
                  final next = settings.language == AppLanguage.ru
                      ? AppLanguage.en
                      : AppLanguage.ru;
                  ref.read(settingsProvider.notifier).setLanguage(next);
                },
                child: Text(
                  settings.language.name.toUpperCase(),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: c.textSecondary,
                  ),
                ),
              ),
            if (showVerticalStudio)
              IconButton(
                tooltip: 'Vertical Video Studio',
                onPressed: () => showVerticalVideoStudio(context, ref),
                icon: const Icon(FluentIcons.phone_20_regular, size: 18),
              ),
            if (showPublish) ...[
              const SizedBox(width: 4),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (_) => const PublishingCenterDialog(),
                  );
                },
                icon: const Icon(FluentIcons.cloud_arrow_up_20_regular, size: 16),
                label: Text(
                  s.publishButton,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 6),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: c.primary,
                foregroundColor: c.onPrimary,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () async {
                final project = ref.read(projectProvider).project;
                final result = await showDialog<Object>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => const ExportDialog(offerPublish: true),
                );
                if (!context.mounted || result is! PublishExportSelection) {
                  return;
                }
                await showDialog<void>(
                  context: context,
                  builder: (_) => PublishingCenterDialog(
                    project: project,
                    exportedPath: result.path,
                  ),
                );
              },
              icon: const Icon(FluentIcons.arrow_export_up_20_regular, size: 16),
              label: Text(
                s.exportVideo,
                style: const TextStyle(
                    fontWeight: FontWeight.w700, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
