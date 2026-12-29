import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/l10n/app_localizations.dart';
import '../../core/theme/vexumi_theme.dart';
import '../../core/time/rational_time.dart';
import '../../data/sqlite_cache_service.dart';
import '../../native/window_drop_service.dart';
import '../../state/project_provider.dart';
import '../../state/settings_provider.dart';
import '../widgets/common/vexumi_menu_item.dart';
import '../widgets/dialogs/twitch_clips_dialog.dart';
import '../widgets/top_toolbar.dart';
import 'settings_screen.dart';

enum MainMenuSection { home, allProjects, settings }

enum ProjectSortField { modified, created, name }

class MainMenuScreen extends ConsumerStatefulWidget {
  const MainMenuScreen({super.key});

  @override
  ConsumerState<MainMenuScreen> createState() => _MainMenuScreenState();
}

class _MainMenuScreenState extends ConsumerState<MainMenuScreen> {
  MainMenuSection _section = MainMenuSection.home;
  ProjectSortField _sortField = ProjectSortField.modified;
  bool _gridView = true;
  String _searchQuery = '';
  String? _selectedFolderId; // null = all/general projects
  final TextEditingController _searchCtrl = TextEditingController();
  WindowDropService? _windowDropService;

  @override
  void initState() {
    super.initState();
    _windowDropService = ref.read(windowDropProvider.notifier);
    _windowDropService?.addDropListener(_onExternalDrop);
  }

  Future<void> _onExternalDrop(List<String> files, Offset globalPos) async {
    if (!mounted || files.isEmpty) return;
    await ref
        .read(projectProvider.notifier)
        .handleExternalDroppedFiles(files, addToTimeline: false);
  }

  @override
  void dispose() {
    _windowDropService?.removeDropListener(_onExternalDrop);
    _searchCtrl.dispose();
    super.dispose();
  }

  List<RecentProjectEntry> _filteredAndSorted(List<RecentProjectEntry> input) {
    final folderFiltered = _selectedFolderId == null
        ? List<RecentProjectEntry>.from(input)
        : input.where((p) => p.folderId == _selectedFolderId).toList();

    final q = _searchQuery.trim().toLowerCase();
    final filtered = q.isEmpty
        ? folderFiltered
        : folderFiltered
            .where((p) => p.name.toLowerCase().contains(q))
            .toList();

    filtered.sort((a, b) {
      return switch (_sortField) {
        ProjectSortField.modified => b.updatedAt.compareTo(a.updatedAt),
        ProjectSortField.created => b.createdAt.compareTo(a.createdAt),
        ProjectSortField.name =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      };
    });
    return filtered;
  }

  Future<void> _showCreateFolderDialog(
    BuildContext context,
    AppStrings s,
  ) async {
    final ctrl = TextEditingController();
    final presets = const [
      'Для YouTube',
      'Для TikTok',
      'Twitch Highlights',
      'Черновики',
      'Готовые ролики',
    ];

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = VexumiColors.of(ctx);
        return AlertDialog(
          title: Row(
            children: [
              Icon(FluentIcons.folder_add_20_regular,
                  color: c.primary, size: 20),
              const SizedBox(width: 10),
              Text(s.createFolder),
            ],
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  decoration: InputDecoration(labelText: s.folderNameLabel),
                  onSubmitted: (_) => Navigator.of(ctx).pop(true),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: presets
                      .map(
                        (preset) => ActionChip(
                          label: Text(preset,
                              style: const TextStyle(fontSize: 11.5)),
                          onPressed: () => ctrl.text = preset,
                        ),
                      )
                      .toList(),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(FluentIcons.add_20_regular, size: 17),
              label: Text(s.create),
            ),
          ],
        );
      },
    );

    final name = ctrl.text.trim();
    ctrl.dispose();
    if (confirmed == true && name.isNotEmpty) {
      final created = ref.read(projectProvider.notifier).createFolder(name);
      if (mounted) {
        setState(() {
          _selectedFolderId = created.id;
          if (_section == MainMenuSection.settings) {
            _section = MainMenuSection.allProjects;
          }
        });
      }
    }
  }

  Future<void> _showRenameFolderDialog(
    BuildContext context,
    AppStrings s,
    ProjectFolderEntry folder,
  ) async {
    final ctrl = TextEditingController(text: folder.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = VexumiColors.of(ctx);
        return AlertDialog(
          title: Row(
            children: [
              Icon(FluentIcons.edit_20_regular, color: c.primary, size: 20),
              const SizedBox(width: 10),
              Text(s.renameFolder),
            ],
          ),
          content: SizedBox(
            width: 380,
            child: TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(labelText: s.folderNameLabel),
              onSubmitted: (_) => Navigator.of(ctx).pop(true),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.saveProject),
            ),
          ],
        );
      },
    );
    final nextName = ctrl.text.trim();
    ctrl.dispose();
    if (confirmed == true && nextName.isNotEmpty) {
      ref.read(projectProvider.notifier).renameFolder(folder.id, nextName);
    }
  }

  Future<void> _showDeleteFolderDialog(
    BuildContext context,
    AppStrings s,
    ProjectFolderEntry folder,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = VexumiColors.of(ctx);
        return AlertDialog(
          title: Row(
            children: [
              Icon(FluentIcons.delete_20_regular, color: c.danger, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(s.deleteFolder)),
            ],
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  folder.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  s.deleteFolderConfirmBody,
                  style: TextStyle(fontSize: 13, color: c.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: c.danger,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(FluentIcons.delete_20_regular, size: 17),
              label: Text(s.deleteFolder),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      if (_selectedFolderId == folder.id) {
        setState(() => _selectedFolderId = null);
      }
      ref.read(projectProvider.notifier).deleteFolder(folder.id);
    }
  }

  Future<void> _showCreateProjectDialog(
      BuildContext context, AppStrings s) async {
    final nameCtrl = TextEditingController(
      text: s.isRu ? 'Новый проект' : 'Untitled Project',
    );
    var width = 1920;
    var height = 1080;
    var fps = FrameRate.fps30;

    const resPresets = <(String, int, int)>[
      ('16:9 Full HD (1920×1080)', 1920, 1080),
      ('16:9 HD (1280×720)', 1280, 720),
      ('16:9 4K UHD (3840×2160)', 3840, 2160),
      ('9:16 Vertical (1080×1920)', 1080, 1920),
      ('1:1 Square (1080×1080)', 1080, 1080),
    ];

    ModalRoute<bool>? dialogRoute;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        dialogRoute = ModalRoute.of<bool>(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = VexumiColors.of(ctx);
            final matched = resPresets
                .where((r) => r.$2 == width && r.$3 == height)
                .firstOrNull;
            return AlertDialog(
              title: Row(
                children: [
                  Icon(FluentIcons.add_circle_20_regular,
                      color: c.primary, size: 20),
                  const SizedBox(width: 10),
                  Text(s.createProject),
                ],
              ),
              content: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      autofocus: true,
                      decoration: InputDecoration(
                        labelText: s.projectNameLabel,
                      ),
                      onSubmitted: (_) => Navigator.of(ctx).pop(true),
                    ),
                    const SizedBox(height: 14),
                    DropdownButtonFormField<String>(
                      initialValue: matched?.$1 ?? resPresets.first.$1,
                      decoration: InputDecoration(
                        labelText: s.resolution,
                      ),
                      items: resPresets
                          .map((r) =>
                              DropdownMenuItem(value: r.$1, child: Text(r.$1)))
                          .toList(),
                      onChanged: (val) {
                        final picked =
                            resPresets.where((r) => r.$1 == val).firstOrNull;
                        if (picked != null) {
                          setDialogState(() {
                            width = picked.$2;
                            height = picked.$3;
                          });
                        }
                      },
                    ),
                    const SizedBox(height: 14),
                    DropdownButtonFormField<FrameRate>(
                      initialValue: fps,
                      decoration: InputDecoration(
                        labelText: s.frameRate,
                      ),
                      items: FrameRate.presets
                          .map((f) =>
                              DropdownMenuItem(value: f, child: Text(f.label)))
                          .toList(),
                      onChanged: (val) {
                        if (val != null) {
                          setDialogState(() => fps = val);
                        }
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(s.cancel),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  icon: const Icon(FluentIcons.add_20_regular, size: 17),
                  label: Text(s.create),
                ),
              ],
            );
          },
        );
      },
    );

    // The dialog still uses the controller during its exit transition.
    await dialogRoute?.completed;
    final chosenName = nameCtrl.text.trim();
    nameCtrl.dispose();

    if (confirmed == true && mounted) {
      await ref.read(projectProvider.notifier).createAndOpenProject(
            name: chosenName.isEmpty
                ? (s.isRu ? 'Новый проект' : 'Untitled Project')
                : chosenName,
            width: width,
            height: height,
            fps: fps,
          );
    }
  }

  Future<void> _showRenameDialog(
    BuildContext context,
    AppStrings s,
    RecentProjectEntry entry,
  ) async {
    final ctrl = TextEditingController(text: entry.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = VexumiColors.of(ctx);
        return AlertDialog(
          title: Row(
            children: [
              Icon(FluentIcons.edit_20_regular, color: c.primary, size: 20),
              const SizedBox(width: 10),
              Text(s.renameProject),
            ],
          ),
          content: SizedBox(
            width: 380,
            child: TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(labelText: s.projectNameLabel),
              onSubmitted: (_) => Navigator.of(ctx).pop(true),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.saveProject),
            ),
          ],
        );
      },
    );
    final nextName = ctrl.text.trim();
    ctrl.dispose();
    if (confirmed == true && nextName.isNotEmpty) {
      await ref
          .read(projectProvider.notifier)
          .renameSavedProject(entry, nextName);
    }
  }

  Future<void> _showDeleteConfirmDialog(
    BuildContext context,
    AppStrings s,
    RecentProjectEntry entry,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = VexumiColors.of(ctx);
        return AlertDialog(
          title: Row(
            children: [
              Icon(FluentIcons.delete_20_regular, color: c.danger, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(s.deleteProjectConfirmTitle)),
            ],
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  s.deleteProjectConfirmBody,
                  style: TextStyle(fontSize: 13, color: c.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: c.danger,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(FluentIcons.delete_20_regular, size: 17),
              label: Text(s.deleteClip),
            ),
          ],
        );
      },
    );
    if (confirmed == true) {
      await ref.read(projectProvider.notifier).deleteSavedProject(entry);
    }
  }

  Future<void> _locateMissingProjectFile(RecentProjectEntry entry) async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Vexumi Project', extensions: ['vxproj', 'json']),
      ],
    );
    if (file != null) {
      await ref
          .read(projectProvider.notifier)
          .relinkSavedProject(entry, file.path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final projState = ref.watch(projectProvider);
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final c = VexumiColors.of(context);

    return Scaffold(
      backgroundColor: c.background,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            final isCompact = constraints.maxWidth < 760;
            if (isCompact) {
              return Column(
                children: [
                  _buildCompactTopBar(context, s, c),
                  Expanded(
                    child: _section == MainMenuSection.settings
                        ? const SettingsView()
                        : _buildProjectsContent(
                            context, s, c, projState, isCompact: true),
                  ),
                  NavigationBar(
                    height: 60,
                    backgroundColor: c.surface,
                    selectedIndex: _section.index,
                    onDestinationSelected: (idx) => setState(
                        () => _section = MainMenuSection.values[idx]),
                    destinations: [
                      NavigationDestination(
                        icon: const Icon(FluentIcons.home_20_regular),
                        selectedIcon: const Icon(FluentIcons.home_20_filled),
                        label: s.homeNav,
                      ),
                      NavigationDestination(
                        icon: const Icon(FluentIcons.folder_20_regular),
                        selectedIcon: const Icon(FluentIcons.folder_20_filled),
                        label: s.allProjectsNav,
                      ),
                      NavigationDestination(
                        icon: const Icon(FluentIcons.settings_20_regular),
                        selectedIcon:
                            const Icon(FluentIcons.settings_20_filled),
                        label: s.settingsNav,
                      ),
                    ],
                  ),
                ],
              );
            }

            return Row(
              children: [
                _buildSidebar(context, s, c, projState),
                Expanded(
                  child: _section == MainMenuSection.settings
                      ? const SettingsView()
                      : _buildProjectsContent(
                          context, s, c, projState, isCompact: false),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  // Issue 5 fix: Removed decorative icon next to Vexumi Studio title
  Widget _buildCompactTopBar(
      BuildContext context, AppStrings s, VexumiPalette c) {
    return Container(
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              s.appTitle,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
              ),
            ),
          ),
          OutlinedButton.icon(
            onPressed: () => ref.read(projectProvider.notifier).openEditor(),
            icon: const Icon(FluentIcons.edit_16_regular, size: 15),
            label: Text(s.returnToEditor),
          ),
        ],
      ),
    );
  }

  // Issue 5 fix + Stage 2 Project Folders section in Sidebar
  Widget _buildSidebar(
    BuildContext context,
    AppStrings s,
    VexumiPalette c,
    ProjectState projState,
  ) {
    final folders = projState.projectFolders;
    final allProjects = projState.recentProjects;

    return Container(
      width: 248,
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: c.border)),
      ),
      child: Material(
        color: c.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          // Clean brand header without extra decorative icon
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
            child: Text(
              s.appTitle,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: c.textPrimary,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 11),
              ),
              onPressed: () => _showCreateProjectDialog(context, s),
              icon: const Icon(FluentIcons.add_20_regular, size: 18),
              label: Text(s.createProject),
            ),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onPressed: () => TopToolbar.openProjectFlow(ref),
              icon: const Icon(FluentIcons.folder_open_20_regular, size: 17),
              label: Text(s.openFromDisk),
            ),
          ),
          if (!ref.watch(settingsProvider.select((v) => v.aiDisabled))) ...[
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (_) => const TwitchClipsDialog(),
                  );
                },
                icon: Icon(FluentIcons.sparkle_20_regular,
                    size: 17, color: c.primary),
                label: Text(s.twitchClipsButton),
              ),
            ),
          ],
          const SizedBox(height: 16),
          const Divider(height: 1),
          const SizedBox(height: 8),
          _SidebarNavTile(
            icon: FluentIcons.home_20_regular,
            activeIcon: FluentIcons.home_20_filled,
            label: s.homeNav,
            selected:
                _section == MainMenuSection.home && _selectedFolderId == null,
            onTap: () => setState(() {
              _section = MainMenuSection.home;
              _selectedFolderId = null;
            }),
          ),
          DragTarget<RecentProjectEntry>(
            onWillAcceptWithDetails: (details) =>
                details.data.folderId != null,
            onAcceptWithDetails: (details) {
              ref
                  .read(projectProvider.notifier)
                  .moveProjectToFolder(details.data.id, null);
            },
            builder: (ctx, candidates, _) => _SidebarNavTile(
              icon: FluentIcons.folder_20_regular,
              activeIcon: FluentIcons.folder_20_filled,
              label: s.allProjectsNav,
              badgeCount: allProjects.length,
              highlighted: candidates.isNotEmpty,
              selected: _section == MainMenuSection.allProjects &&
                  _selectedFolderId == null,
              onTap: () => setState(() {
                _section = MainMenuSection.allProjects;
                _selectedFolderId = null;
              }),
            ),
          ),
          _SidebarNavTile(
            icon: FluentIcons.settings_20_regular,
            activeIcon: FluentIcons.settings_20_filled,
            label: s.settingsNav,
            selected: _section == MainMenuSection.settings,
            onTap: () => setState(() => _section = MainMenuSection.settings),
          ),
          const SizedBox(height: 10),
          const Divider(height: 1),
          // Project Folders Section
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 10, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    s.foldersSectionTitle.toUpperCase(),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.6,
                      color: c.textMuted,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: s.createFolder,
                  visualDensity: VisualDensity.compact,
                  icon: Icon(FluentIcons.folder_add_20_regular,
                      size: 17, color: c.primary),
                  onPressed: () => _showCreateFolderDialog(context, s),
                ),
              ],
            ),
          ),
          Expanded(
            child: folders.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    child: Text(
                      s.isRu
                          ? 'Создайте папки (например, «Для YouTube» или «Для TikTok») и перетаскивайте в них проекты.'
                          : 'Create folders (e.g., "For YouTube" or "For TikTok") and drag projects into them.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textMuted,
                        height: 1.35,
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    itemCount: folders.length,
                    itemBuilder: (ctx, i) {
                      final folder = folders[i];
                      final count = allProjects
                          .where((p) => p.folderId == folder.id)
                          .length;
                      final isSelected = _selectedFolderId == folder.id &&
                          _section != MainMenuSection.settings;

                      return DragTarget<RecentProjectEntry>(
                        onWillAcceptWithDetails: (details) =>
                            details.data.folderId != folder.id,
                        onAcceptWithDetails: (details) {
                          ref
                              .read(projectProvider.notifier)
                              .moveProjectToFolder(
                                details.data.id,
                                folder.id,
                              );
                        },
                        builder: (ctx, candidates, _) {
                          return _SidebarFolderTile(
                            folder: folder,
                            count: count,
                            selected: isSelected,
                            dropHighlighted: candidates.isNotEmpty,
                            strings: s,
                            onTap: () => setState(() {
                              _selectedFolderId = folder.id;
                              if (_section == MainMenuSection.settings) {
                                _section = MainMenuSection.allProjects;
                              }
                            }),
                            onRename: () =>
                                _showRenameFolderDialog(context, s, folder),
                            onDelete: () =>
                                _showDeleteFolderDialog(context, s, folder),
                          );
                        },
                      );
                    },
                  ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(14),
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onPressed: () => ref.read(projectProvider.notifier).openEditor(),
              icon: const Icon(FluentIcons.video_20_regular, size: 17),
              label: Text(s.returnToEditor),
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _buildProjectsContent(
    BuildContext context,
    AppStrings s,
    VexumiPalette c,
    ProjectState projState, {
    required bool isCompact,
  }) {
    final allProjects = projState.recentProjects;
    final folders = projState.projectFolders;
    final activeFolder = folders
        .where((f) => f.id == _selectedFolderId)
        .firstOrNull;
    final filtered = _filteredAndSorted(allProjects);

    final sectionTitle = activeFolder != null
        ? activeFolder.name
        : (_section == MainMenuSection.home ? s.homeNav : s.allProjectsNav);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (projState.errorBanner != null)
          Container(
            margin: const EdgeInsets.fromLTRB(24, 16, 24, 0),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: c.danger.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.danger),
            ),
            child: Row(
              children: [
                Icon(FluentIcons.warning_20_regular, color: c.danger, size: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    projState.errorBanner!,
                    style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                  ),
                ),
                IconButton(
                  icon: const Icon(FluentIcons.dismiss_16_regular, size: 16),
                  onPressed: () =>
                      ref.read(projectProvider.notifier).clearErrorBanner(),
                ),
              ],
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(isCompact ? 16 : 28,
              isCompact ? 16 : 26, isCompact ? 16 : 28, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        if (activeFolder != null) ...[
                          Icon(FluentIcons.folder_24_filled,
                              color: c.primary, size: 22),
                          const SizedBox(width: 8),
                        ],
                        Flexible(
                          child: Text(
                            sectionTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: isCompact ? 18 : 24,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: c.surfaceElevated,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: c.borderSubtle),
                          ),
                          child: Text(
                            '${filtered.length}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isCompact) ...[
                    IconButton(
                      tooltip: s.createFolder,
                      onPressed: () => _showCreateFolderDialog(context, s),
                      icon: const Icon(FluentIcons.folder_add_20_regular),
                    ),
                    IconButton(
                      tooltip: s.openFromDisk,
                      onPressed: () => TopToolbar.openProjectFlow(ref),
                      icon: const Icon(FluentIcons.folder_open_20_regular),
                    ),
                    const SizedBox(width: 6),
                    FilledButton.icon(
                      onPressed: () => _showCreateProjectDialog(context, s),
                      icon: const Icon(FluentIcons.add_20_regular, size: 17),
                      label: Text(s.createProject),
                    ),
                  ] else ...[
                    OutlinedButton.icon(
                      onPressed: () => _showCreateFolderDialog(context, s),
                      icon: const Icon(FluentIcons.folder_add_20_regular,
                          size: 17),
                      label: Text(s.createFolder),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      onPressed: () => TopToolbar.openProjectFlow(ref),
                      icon: const Icon(FluentIcons.folder_open_20_regular,
                          size: 17),
                      label: Text(s.openFromDisk),
                    ),
                    const SizedBox(width: 10),
                    FilledButton.icon(
                      onPressed: () => _showCreateProjectDialog(context, s),
                      icon: const Icon(FluentIcons.add_20_regular, size: 17),
                      label: Text(s.createProject),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: isCompact ? double.infinity : 320,
                    height: 38,
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _searchQuery = v),
                      style: TextStyle(fontSize: 13, color: c.textPrimary),
                      decoration: InputDecoration(
                        hintText: s.searchProjectsHint,
                        prefixIcon: Icon(
                          FluentIcons.search_20_regular,
                          size: 18,
                          color: c.textMuted,
                        ),
                        suffixIcon: _searchQuery.isNotEmpty
                            ? IconButton(
                                icon: const Icon(
                                    FluentIcons.dismiss_16_regular,
                                    size: 15),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  setState(() => _searchQuery = '');
                                },
                              )
                            : null,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 12),
                      ),
                    ),
                  ),
                  Material(
                    color: c.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: c.border),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Container(
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: DropdownButtonHideUnderline(
                        // Issue 3 fix: Inherit Theme textTheme.bodyMedium so popup items use the selected UI font
                        child: DropdownButton<ProjectSortField>(
                          value: _sortField,
                          icon: Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Icon(FluentIcons.arrow_sort_20_regular,
                                size: 16, color: c.textSecondary),
                          ),
                          style:
                              Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    fontSize: 12.5,
                                    color: c.textPrimary,
                                  ),
                          dropdownColor: c.surfaceElevated,
                          items: [
                            DropdownMenuItem(
                              value: ProjectSortField.modified,
                              child: Text(s.sortByModified),
                            ),
                            DropdownMenuItem(
                              value: ProjectSortField.created,
                              child: Text(s.sortByCreated),
                            ),
                            DropdownMenuItem(
                              value: ProjectSortField.name,
                              child: Text(s.sortByName),
                            ),
                          ],
                          onChanged: (val) {
                            if (val != null) {
                              setState(() => _sortField = val);
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  Material(
                    color: c.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: c.border),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: SizedBox(
                      height: 38,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: s.gridView,
                            icon: Icon(
                              _gridView
                                  ? FluentIcons.grid_20_filled
                                  : FluentIcons.grid_20_regular,
                              size: 18,
                              color: _gridView ? c.primary : c.textMuted,
                            ),
                            onPressed: () => setState(() => _gridView = true),
                          ),
                          IconButton(
                            tooltip: s.listView,
                            icon: Icon(
                              !_gridView
                                  ? FluentIcons.apps_list_20_filled
                                  : FluentIcons.apps_list_20_regular,
                              size: 18,
                              color: !_gridView ? c.primary : c.textMuted,
                            ),
                            onPressed: () => setState(() => _gridView = false),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              if (folders.isNotEmpty) ...[
                const SizedBox(height: 12),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: Text('${s.allProjectsNav} (${allProjects.length})'),
                          selected: _selectedFolderId == null,
                          onSelected: (_) =>
                              setState(() => _selectedFolderId = null),
                        ),
                      ),
                      ...folders.map((folder) {
                        final fCount = allProjects
                            .where((p) => p.folderId == folder.id)
                            .length;
                        return Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: DragTarget<RecentProjectEntry>(
                            onWillAcceptWithDetails: (d) =>
                                d.data.folderId != folder.id,
                            onAcceptWithDetails: (d) {
                              ref
                                  .read(projectProvider.notifier)
                                  .moveProjectToFolder(d.data.id, folder.id);
                            },
                            builder: (ctx, cand, _) => ChoiceChip(
                              avatar: Icon(
                                FluentIcons.folder_16_regular,
                                size: 15,
                                color: _selectedFolderId == folder.id ||
                                        cand.isNotEmpty
                                    ? c.primary
                                    : c.textSecondary,
                              ),
                              label: Text('${folder.name} ($fCount)'),
                              selected: _selectedFolderId == folder.id ||
                                  cand.isNotEmpty,
                              onSelected: (_) => setState(
                                () => _selectedFolderId =
                                    _selectedFolderId == folder.id
                                        ? null
                                        : folder.id,
                              ),
                            ),
                          ),
                        );
                      }),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: allProjects.isEmpty
              ? _buildEmptyProjectsState(context, s, c)
              : filtered.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(FluentIcons.folder_open_24_regular,
                              size: 40, color: c.textMuted),
                          const SizedBox(height: 12),
                          Text(
                            activeFolder != null && _searchQuery.isEmpty
                                ? (s.isRu
                                    ? 'В папке «${activeFolder.name}» пока нет проектов. Перетащите проект сюда или выберите папку в меню карточки.'
                                    : 'Folder "${activeFolder.name}" is empty. Drag a project here or move it via the card menu.')
                                : s.noSearchResults,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13.5,
                              color: c.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    )
                  : _gridView
                      ? GridView.builder(
                          padding: EdgeInsets.all(isCompact ? 16 : 28),
                          gridDelegate:
                              const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 300,
                            mainAxisSpacing: 16,
                            crossAxisSpacing: 16,
                            childAspectRatio: 1.15,
                          ),
                          itemCount: filtered.length,
                          itemBuilder: (ctx, i) => _ProjectCardGrid(
                            entry: filtered[i],
                            folders: folders,
                            strings: s,
                            onOpen: () => _handleOpenEntry(filtered[i]),
                            onRename: () =>
                                _showRenameDialog(context, s, filtered[i]),
                            onDuplicate: () => ref
                                .read(projectProvider.notifier)
                                .duplicateSavedProject(filtered[i]),
                            onLocate: () =>
                                _locateMissingProjectFile(filtered[i]),
                            onDelete: () => _showDeleteConfirmDialog(
                                context, s, filtered[i]),
                            onMoveToFolder: (folderId) => ref
                                .read(projectProvider.notifier)
                                .moveProjectToFolder(
                                  filtered[i].id,
                                  folderId,
                                ),
                          ),
                        )
                      : ListView.separated(
                          padding: EdgeInsets.all(isCompact ? 16 : 28),
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) =>
                              const SizedBox(height: 10),
                          itemBuilder: (ctx, i) => _ProjectCardListTile(
                            entry: filtered[i],
                            folders: folders,
                            strings: s,
                            onOpen: () => _handleOpenEntry(filtered[i]),
                            onRename: () =>
                                _showRenameDialog(context, s, filtered[i]),
                            onDuplicate: () => ref
                                .read(projectProvider.notifier)
                                .duplicateSavedProject(filtered[i]),
                            onLocate: () =>
                                _locateMissingProjectFile(filtered[i]),
                            onDelete: () => _showDeleteConfirmDialog(
                                context, s, filtered[i]),
                            onMoveToFolder: (folderId) => ref
                                .read(projectProvider.notifier)
                                .moveProjectToFolder(
                                  filtered[i].id,
                                  folderId,
                                ),
                          ),
                        ),
        ),
      ],
    );
  }

  Future<void> _handleOpenEntry(RecentProjectEntry entry) async {
    if (entry.isMissing) {
      await _locateMissingProjectFile(entry);
      return;
    }
    await ref.read(projectProvider.notifier).openProject(entry.filePath);
  }

  Widget _buildEmptyProjectsState(
      BuildContext context, AppStrings s, VexumiPalette c) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: c.surfaceElevated,
                  shape: BoxShape.circle,
                  border: Border.all(color: c.border),
                ),
                child: Icon(
                  FluentIcons.video_clip_24_regular,
                  size: 28,
                  color: c.primary,
                ),
              ),
              const SizedBox(height: 18),
              Text(
                s.emptyProjectsTitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                s.emptyProjectsSubtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: c.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 22),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () => _showCreateProjectDialog(context, s),
                    icon: const Icon(FluentIcons.add_20_regular, size: 18),
                    label: Text(s.createFirstProject),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => TopToolbar.openProjectFlow(ref),
                    icon: const Icon(FluentIcons.folder_open_20_regular,
                        size: 17),
                    label: Text(s.openFromDisk),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarNavTile extends StatelessWidget {
  const _SidebarNavTile({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badgeCount,
    this.highlighted = false,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? badgeCount;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final active = selected || highlighted;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: Material(
        color: active ? c.primaryMuted : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: highlighted ? BorderSide(color: c.primary) : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  active ? activeIcon : icon,
                  size: 19,
                  color: active ? c.primary : c.textSecondary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: active ? c.textPrimary : c.textSecondary,
                    ),
                  ),
                ),
                if (badgeCount != null)
                  Text(
                    '$badgeCount',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: active ? c.primary : c.textMuted,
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

class _SidebarFolderTile extends StatelessWidget {
  const _SidebarFolderTile({
    required this.folder,
    required this.count,
    required this.selected,
    required this.dropHighlighted,
    required this.strings,
    required this.onTap,
    required this.onRename,
    required this.onDelete,
  });

  final ProjectFolderEntry folder;
  final int count;
  final bool selected;
  final bool dropHighlighted;
  final AppStrings strings;
  final VoidCallback onTap;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final active = selected || dropHighlighted;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: Material(
        color: active ? c.primaryMuted : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side:
              dropHighlighted ? BorderSide(color: c.primary) : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Icon(
                  active
                      ? FluentIcons.folder_20_filled
                      : FluentIcons.folder_20_regular,
                  size: 18,
                  color: active ? c.primary : c.textSecondary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    folder.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: active ? c.textPrimary : c.textSecondary,
                    ),
                  ),
                ),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: active ? c.primary : c.textMuted,
                  ),
                ),
                PopupMenuButton<String>(
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    FluentIcons.more_horizontal_16_regular,
                    size: 16,
                    color: c.textMuted,
                  ),
                  onSelected: (v) {
                    if (v == 'rename') onRename();
                    if (v == 'delete') onDelete();
                  },
                  itemBuilder: (_) => [
                    buildVexumiPopupMenuItem(
                      value: 'rename',
                      icon: FluentIcons.edit_20_regular,
                      label: strings.renameFolder,
                    ),
                    buildVexumiPopupMenuItem(
                      value: 'delete',
                      icon: FluentIcons.delete_20_regular,
                      label: strings.deleteFolder,
                      isDanger: true,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _formatProjectDate(DateTime dt) {
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(dt.day)}.${pad(dt.month)}.${dt.year} ${pad(dt.hour)}:${pad(dt.minute)}';
}

List<PopupMenuEntry<String>> _buildProjectMenuEntries(
  RecentProjectEntry entry,
  List<ProjectFolderEntry> folders,
  AppStrings s,
) {
  return [
    buildVexumiPopupMenuItem(
      value: 'open',
      icon: FluentIcons.folder_open_20_regular,
      label: entry.isMissing ? s.locateFile : s.openProject,
    ),
    buildVexumiPopupMenuItem(
      value: 'rename',
      icon: FluentIcons.edit_20_regular,
      label: s.renameProject,
      enabled: !entry.isMissing,
    ),
    buildVexumiPopupMenuItem(
      value: 'duplicate',
      icon: FluentIcons.copy_20_regular,
      label: s.duplicateProject,
      enabled: !entry.isMissing,
    ),
    if (entry.isMissing)
      buildVexumiPopupMenuItem(
        value: 'locate',
        icon: FluentIcons.link_20_regular,
        label: s.locateFile,
      ),
    if (folders.isNotEmpty || entry.folderId != null) ...[
      const PopupMenuDivider(),
      if (entry.folderId != null)
        buildVexumiPopupMenuItem(
          value: 'folder:__none__',
          icon: FluentIcons.folder_arrow_right_20_regular,
          label: s.returnToGeneralList,
        ),
      ...folders.where((f) => f.id != entry.folderId).map(
            (f) => buildVexumiPopupMenuItem(
              value: 'folder:${f.id}',
              icon: FluentIcons.folder_20_regular,
              label: '${s.moveToFolder}: ${f.name}',
            ),
          ),
    ],
    const PopupMenuDivider(),
    buildVexumiPopupMenuItem(
      value: 'delete',
      icon: FluentIcons.delete_20_regular,
      label: s.deleteProject,
      isDanger: true,
    ),
  ];
}

class _ProjectCardGrid extends StatefulWidget {
  const _ProjectCardGrid({
    required this.entry,
    required this.folders,
    required this.strings,
    required this.onOpen,
    required this.onRename,
    required this.onDuplicate,
    required this.onLocate,
    required this.onDelete,
    required this.onMoveToFolder,
  });

  final RecentProjectEntry entry;
  final List<ProjectFolderEntry> folders;
  final AppStrings strings;
  final VoidCallback onOpen;
  final VoidCallback onRename;
  final VoidCallback onDuplicate;
  final VoidCallback onLocate;
  final VoidCallback onDelete;
  final ValueChanged<String?> onMoveToFolder;

  @override
  State<_ProjectCardGrid> createState() => _ProjectCardGridState();
}

class _ProjectCardGridState extends State<_ProjectCardGrid> {
  bool _hovered = false;

  void _handleMenuAction(String action) {
    if (action.startsWith('folder:')) {
      final target = action.substring('folder:'.length);
      widget.onMoveToFolder(target == '__none__' ? null : target);
      return;
    }
    switch (action) {
      case 'open':
        widget.onOpen();
      case 'rename':
        widget.onRename();
      case 'duplicate':
        widget.onDuplicate();
      case 'locate':
        widget.onLocate();
      case 'delete':
        widget.onDelete();
    }
  }

  Future<void> _showContextMenu(Offset globalPos) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPos & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: _buildProjectMenuEntries(
        widget.entry,
        widget.folders,
        widget.strings,
      ),
    );
    if (selected != null) {
      _handleMenuAction(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final entry = widget.entry;
    final s = widget.strings;
    final thumbFile =
        entry.thumbnailPath != null ? File(entry.thumbnailPath!) : null;
    final hasThumb = thumbFile != null && thumbFile.existsSync();
    final folderName = widget.folders
        .where((f) => f.id == entry.folderId)
        .map((f) => f.name)
        .firstOrNull;

    final borderColor = entry.isMissing
        ? c.danger.withValues(alpha: 0.8)
        : (_hovered ? c.primary : c.border);

    // Issue 4 fix: Use foregroundDecoration on top of the clipped container so the
    // upper rounded corners are never obscured by the top thumbnail Container/Image.
    final cardContent = MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapUp: (d) => _showContextMenu(d.globalPosition),
        child: Material(
          color: c.surface,
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
            onTap: widget.onOpen,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
                border: Border.all(
                  color: borderColor,
                  width: _hovered ? 1.5 : 1.0,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (hasThumb)
                          Image.file(thumbFile, fit: BoxFit.cover)
                        else
                          Container(
                            color: c.surfaceElevated,
                            child: Center(
                              child: Icon(
                                entry.isMissing
                                    ? FluentIcons.warning_24_regular
                                    : FluentIcons.video_clip_24_regular,
                                size: 32,
                                color:
                                    entry.isMissing ? c.danger : c.textMuted,
                              ),
                            ),
                          ),
                        Positioned(
                          left: 8,
                          bottom: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.72),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '${entry.resolutionLabel} • ${entry.fps.label}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                        if (folderName != null)
                          Positioned(
                            right: 8,
                            top: 8,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.72),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(FluentIcons.folder_16_filled,
                                      size: 12, color: c.primary),
                                  const SizedBox(width: 4),
                                  Text(
                                    folderName,
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (entry.isMissing)
                          Positioned(
                            left: 8,
                            top: 8,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: c.danger,
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                s.missingFile,
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                entry.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                '${s.modifiedLabel}: ${_formatProjectDate(entry.updatedAt)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        PopupMenuButton<String>(
                          tooltip: s.projectSettings,
                          icon: Icon(
                            FluentIcons.more_horizontal_20_regular,
                            size: 18,
                            color: c.textSecondary,
                          ),
                          onSelected: _handleMenuAction,
                          itemBuilder: (_) => _buildProjectMenuEntries(
                              entry, widget.folders, s),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Draggable<RecentProjectEntry>(
      data: entry,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: c.primary,
            borderRadius: BorderRadius.circular(8),
            boxShadow: const [
              BoxShadow(color: Colors.black45, blurRadius: 10),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(FluentIcons.video_clip_20_filled,
                  size: 16, color: c.onPrimary),
              const SizedBox(width: 8),
              Text(
                entry.name,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.onPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
      child: cardContent,
    );
  }
}

class _ProjectCardListTile extends StatefulWidget {
  const _ProjectCardListTile({
    required this.entry,
    required this.folders,
    required this.strings,
    required this.onOpen,
    required this.onRename,
    required this.onDuplicate,
    required this.onLocate,
    required this.onDelete,
    required this.onMoveToFolder,
  });

  final RecentProjectEntry entry;
  final List<ProjectFolderEntry> folders;
  final AppStrings strings;
  final VoidCallback onOpen;
  final VoidCallback onRename;
  final VoidCallback onDuplicate;
  final VoidCallback onLocate;
  final VoidCallback onDelete;
  final ValueChanged<String?> onMoveToFolder;

  @override
  State<_ProjectCardListTile> createState() => _ProjectCardListTileState();
}

class _ProjectCardListTileState extends State<_ProjectCardListTile> {
  bool _hovered = false;

  void _handleMenuAction(String action) {
    if (action.startsWith('folder:')) {
      final target = action.substring('folder:'.length);
      widget.onMoveToFolder(target == '__none__' ? null : target);
      return;
    }
    switch (action) {
      case 'open':
        widget.onOpen();
      case 'rename':
        widget.onRename();
      case 'duplicate':
        widget.onDuplicate();
      case 'locate':
        widget.onLocate();
      case 'delete':
        widget.onDelete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final entry = widget.entry;
    final strings = widget.strings;
    final thumbFile =
        entry.thumbnailPath != null ? File(entry.thumbnailPath!) : null;
    final hasThumb = thumbFile != null && thumbFile.existsSync();
    final borderColor =
        entry.isMissing ? c.danger : (_hovered ? c.primary : c.border);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
          onTap: widget.onOpen,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
              border: Border.all(
                color: borderColor,
                width: _hovered ? 1.5 : 1.0,
              ),
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox(
                    width: 76,
                    height: 46,
                    child: hasThumb
                        ? Image.file(thumbFile, fit: BoxFit.cover)
                        : Container(
                            color: c.surfaceElevated,
                            child: Icon(
                              entry.isMissing
                                  ? FluentIcons.warning_20_regular
                                  : FluentIcons.video_clip_20_regular,
                              size: 20,
                              color:
                                  entry.isMissing ? c.danger : c.textMuted,
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              entry.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.surfaceElevated,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: c.borderSubtle),
                            ),
                            child: Text(
                              '${entry.resolutionLabel} • ${entry.fps.label}',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: c.textSecondary,
                              ),
                            ),
                          ),
                          if (entry.isMissing) ...[
                            const SizedBox(width: 6),
                            Text(
                              strings.fileMissingOrMoved,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: c.danger,
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${strings.modifiedLabel}: ${_formatProjectDate(entry.updatedAt)} • ${entry.filePath}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: c.textMuted),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  icon: Icon(FluentIcons.more_horizontal_20_regular,
                      size: 18, color: c.textSecondary),
                  onSelected: _handleMenuAction,
                  itemBuilder: (_) => _buildProjectMenuEntries(
                      entry, widget.folders, strings),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
