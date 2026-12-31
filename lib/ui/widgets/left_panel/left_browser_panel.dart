import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/effects.dart';
import '../../../domain/models/media_asset.dart';
import '../../../native/window_drop_service.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/vexumi_menu_item.dart';

enum _LeftTab { media, text, effects, transitions }

enum _MediaFilter { all, video, image, audio }

class LeftBrowserPanel extends ConsumerStatefulWidget {
  const LeftBrowserPanel({super.key});

  @override
  ConsumerState<LeftBrowserPanel> createState() => _LeftBrowserPanelState();
}

class _LeftBrowserPanelState extends ConsumerState<LeftBrowserPanel> {
  _LeftTab _tab = _LeftTab.media;
  _MediaFilter _filter = _MediaFilter.all;

  Future<void> _importFiles() async {
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Media Files',
          extensions: [
            'mp4',
            'mov',
            'mkv',
            'avi',
            'webm',
            'png',
            'jpg',
            'jpeg',
            'bmp',
            'webp',
            'mp3',
            'wav',
            'aac',
            'flac',
            'ogg',
            'm4a',
          ],
        ),
      ],
    );
    if (files.isNotEmpty) {
      await ref
          .read(projectProvider.notifier)
          .importMediaFiles(files.map((f) => f.path).toList());
    }
  }

  Future<void> _relinkAsset(MediaAsset asset) async {
    final file = await openFile();
    if (file != null) {
      await ref.read(projectProvider.notifier).relinkAsset(asset.id, file.path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final projState = ref.watch(projectProvider.select(
        ref.read(projectProvider.notifier).settledState));
    final windowDrop = ref.watch(windowDropProvider);
    final c = VexumiColors.of(context);

    bool isExternalHoveringMedia = false;
    if (windowDrop.isDragging) {
      final box = context.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize) {
        final local = box.globalToLocal(windowDrop.position);
        isExternalHoveringMedia = local.dx >= 0 &&
            local.dy >= 0 &&
            local.dx <= box.size.width &&
            local.dy <= box.size.height;
      }
    }

    return Material(
      color: c.surface,
      animationDuration: Duration.zero,
      child: Stack(
        children: [
          Column(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: c.borderSubtle)),
                ),
                child: Row(
                  children: [
                    _TabPill(
                      icon: FluentIcons.folder_20_regular,
                      activeIcon: FluentIcons.folder_20_filled,
                      label: s.mediaTab,
                      active: _tab == _LeftTab.media,
                      onTap: () => setState(() => _tab = _LeftTab.media),
                    ),
                    _TabPill(
                      icon: FluentIcons.text_t_20_regular,
                      activeIcon: FluentIcons.text_t_20_filled,
                      label: s.textTab,
                      active: _tab == _LeftTab.text,
                      onTap: () => setState(() => _tab = _LeftTab.text),
                    ),
                    _TabPill(
                      icon: FluentIcons.wand_20_regular,
                      activeIcon: FluentIcons.wand_20_filled,
                      label: s.effectsTab,
                      active: _tab == _LeftTab.effects,
                      onTap: () => setState(() => _tab = _LeftTab.effects),
                    ),
                    _TabPill(
                      icon: FluentIcons.video_switch_20_regular,
                      activeIcon: FluentIcons.video_switch_20_filled,
                      label: s.transitionsTab,
                      active: _tab == _LeftTab.transitions,
                      onTap: () => setState(() => _tab = _LeftTab.transitions),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: switch (_tab) {
                  _LeftTab.media => _buildMediaTab(s, projState, c),
                  _LeftTab.text => _buildTextTab(s, c),
                  _LeftTab.effects => _buildEffectsTab(s, c),
                  _LeftTab.transitions => _buildTransitionsTab(s, c),
                },
              ),
            ],
          ),
          if (isExternalHoveringMedia)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    color: (windowDrop.hasUnsupportedFiles
                            ? c.warning
                            : c.primary)
                        .withValues(alpha: 0.12),
                    border: Border.all(
                      color: windowDrop.hasUnsupportedFiles
                          ? c.warning
                          : c.primary,
                      width: 2,
                    ),
                  ),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(16),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: c.surfaceElevated.withValues(alpha: 0.94),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: windowDrop.hasUnsupportedFiles
                            ? c.warning
                            : c.primary,
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          windowDrop.hasUnsupportedFiles
                              ? FluentIcons.warning_24_regular
                              : FluentIcons.arrow_download_24_regular,
                          color: windowDrop.hasUnsupportedFiles
                              ? c.warning
                              : c.primary,
                          size: 26,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          windowDrop.hasUnsupportedFiles
                              ? (s.isRu
                                  ? 'Обнаружен неподдерживаемый формат файла'
                                  : 'Unsupported file format detected')
                              : (s.isRu
                                  ? 'Отпустите для импорта в медиатеку'
                                  : 'Drop files to import into Media Library'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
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
    );
  }

  Widget _buildMediaTab(
      AppStrings s, ProjectState projState, VexumiPalette c) {
    final assets = projState.project.assets.where((a) {
      return switch (_filter) {
        _MediaFilter.all => true,
        _MediaFilter.video => a.type == MediaAssetType.video,
        _MediaFilter.image => a.type == MediaAssetType.image,
        _MediaFilter.audio => a.type == MediaAssetType.audio,
      };
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: c.primary,
                    foregroundColor: c.onPrimary,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  onPressed: projState.isImporting ? null : _importFiles,
                  icon: projState.isImporting
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: c.onPrimary),
                        )
                      : const Icon(FluentIcons.add_20_regular, size: 17),
                  label: Text(
                    s.importMedia,
                    style: const TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 12.5),
                  ),
                ),
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(
            children: [
              _FilterChip(
                label: s.isRu ? 'Все' : 'All',
                selected: _filter == _MediaFilter.all,
                onTap: () => setState(() => _filter = _MediaFilter.all),
              ),
              const SizedBox(width: 6),
              _FilterChip(
                label: s.isRu ? 'Видео' : 'Video',
                selected: _filter == _MediaFilter.video,
                onTap: () => setState(() => _filter = _MediaFilter.video),
              ),
              const SizedBox(width: 6),
              _FilterChip(
                label: s.isRu ? 'Фото' : 'Image',
                selected: _filter == _MediaFilter.image,
                onTap: () => setState(() => _filter = _MediaFilter.image),
              ),
              const SizedBox(width: 6),
              _FilterChip(
                label: s.isRu ? 'Аудио' : 'Audio',
                selected: _filter == _MediaFilter.audio,
                onTap: () => setState(() => _filter = _MediaFilter.audio),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        Expanded(
          child: assets.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.video_clip_24_regular,
                            size: 38, color: c.textMuted),
                        const SizedBox(height: 10),
                        Text(
                          s.dragToTimelineHint,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : GridView.builder(
                  padding: const EdgeInsets.all(10),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 155,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: 1.05,
                  ),
                  itemCount: assets.length,
                  itemBuilder: (ctx, idx) {
                    final asset = assets[idx];
                    final isGeneratingProxy =
                        projState.generatingProxyIds.contains(asset.id);
                    return _MediaAssetTile(
                      asset: asset,
                      strings: s,
                      isGeneratingProxy: isGeneratingProxy,
                      onAdd: () => ref
                          .read(projectProvider.notifier)
                          .addAssetToTimeline(asset),
                      onRelink: () => _relinkAsset(asset),
                      onGenerateProxy: () => ref
                          .read(projectProvider.notifier)
                          .generateProxyForAsset(asset.id),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildTextTab(AppStrings s, VexumiPalette c) {
    final presets = <(String, String)>[
      (s.isRu ? 'Основной заголовок' : 'Center Title', 'Vexumi Studio'),
      (s.isRu ? 'Субтитры' : 'Subtitle', 'Your Subtitle Here'),
      (s.isRu ? 'Нижний титр' : 'Lower Third', 'Name / Role'),
    ];
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        for (final preset in presets)
          Draggable<String>(
            data: preset.$2,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            feedback: Transform.translate(
              offset: const Offset(-70, -20),
              child: Material(
                color: Colors.transparent,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.surfaceElevated.withValues(alpha: 0.92),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: c.primary),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(FluentIcons.text_t_20_regular,
                          size: 16, color: c.textClip),
                      const SizedBox(width: 8),
                      Text(
                        preset.$1,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            child: Card(
              color: c.surfaceElevated,
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(FluentIcons.text_t_20_regular, color: c.textClip),
                title: Text(preset.$1, style: const TextStyle(fontSize: 13)),
                subtitle: Text(preset.$2,
                    style: TextStyle(fontSize: 11, color: c.textSecondary)),
                trailing: IconButton(
                  tooltip: s.addToTimeline,
                  icon:
                      Icon(FluentIcons.add_circle_20_regular, color: c.primary),
                  onPressed: () => ref
                      .read(projectProvider.notifier)
                      .addTextClip(content: preset.$2),
                ),
                onTap: () => ref
                    .read(projectProvider.notifier)
                    .addTextClip(content: preset.$2),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildEffectsTab(AppStrings s, VexumiPalette c) {
    final selectedId = ref.watch(playbackProvider).selectedClipId;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        if (selectedId == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              s.selectClipHint,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
        for (final preset in builtInEffectPresets)
          Card(
            color: c.surfaceElevated,
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              leading: Icon(FluentIcons.wand_20_regular, color: c.primary),
              title: Text(
                s.isRu ? preset.nameRu : preset.nameEn,
                style: const TextStyle(fontSize: 13),
              ),
              onTap: selectedId == null
                  ? null
                  : () => ref
                      .read(projectProvider.notifier)
                      .applyEffectPreset(preset),
            ),
          ),
      ],
    );
  }

  Widget _buildTransitionsTab(AppStrings s, VexumiPalette c) {
    final selectedId = ref.watch(playbackProvider).selectedClipId;
    final clip = ref
        .watch(projectProvider
            .select(ref.read(projectProvider.notifier).settledState))
        .project
        .clipById(selectedId);

    void setTransition(bool isIn, TransitionKind kind) {
      if (clip == null) return;
      final t = ClipTransition(
        kind: kind,
        durationUs: kind == TransitionKind.none ? 0 : 500000,
      );
      ref.read(projectProvider.notifier).updateClip(
            isIn
                ? clip.copyWith(transitionIn: t)
                : clip.copyWith(transitionOut: t),
            description: 'Set transition',
          );
    }

    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        if (clip == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              s.selectClipHint,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
        _TransitionOptionCard(
          title: '${s.crossDissolve} (${s.transitionIn})',
          enabled: clip != null,
          onTap: () => setTransition(true, TransitionKind.crossDissolve),
        ),
        _TransitionOptionCard(
          title: '${s.crossDissolve} (${s.transitionOut})',
          enabled: clip != null,
          onTap: () => setTransition(false, TransitionKind.crossDissolve),
        ),
        _TransitionOptionCard(
          title: '${s.fadeBlack} (${s.transitionIn})',
          enabled: clip != null,
          onTap: () => setTransition(true, TransitionKind.fadeBlack),
        ),
        _TransitionOptionCard(
          title: '${s.fadeBlack} (${s.transitionOut})',
          enabled: clip != null,
          onTap: () => setTransition(false, TransitionKind.fadeBlack),
        ),
        _TransitionOptionCard(
          title: s.reset,
          enabled: clip != null,
          onTap: () {
            if (clip == null) return;
            ref.read(projectProvider.notifier).updateClip(
                  clip.copyWith(
                    transitionIn: const ClipTransition(),
                    transitionOut: const ClipTransition(),
                  ),
                );
          },
        ),
      ],
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Expanded(
      child: Material(
        color: active ? c.primaryMuted : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          hoverColor: active ? c.selectedMutedHoverOverlay : c.hoverOverlay,
          highlightColor:
              active ? c.selectedMutedPressedOverlay : c.pressedOverlay,
          splashColor: active ? c.selectedMutedPressedOverlay : c.primaryMuted,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 7),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  active ? activeIcon : icon,
                  size: 16,
                  color: active ? c.primary : c.textSecondary,
                ),
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    color: active ? c.primary : c.textSecondary,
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

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: selected ? c.primary : c.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: selected ? c.primary : c.borderSubtle,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        hoverColor: selected ? c.selectedHoverOverlay : c.hoverOverlay,
        highlightColor: selected ? c.selectedPressedOverlay : c.pressedOverlay,
        splashColor: selected ? c.selectedPressedOverlay : c.primaryMuted,
        focusColor: c.focusOverlay,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: selected ? c.onPrimary : c.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class _MediaAssetTile extends StatelessWidget {
  const _MediaAssetTile({
    required this.asset,
    required this.strings,
    required this.isGeneratingProxy,
    required this.onAdd,
    required this.onRelink,
    required this.onGenerateProxy,
  });

  final MediaAsset asset;
  final AppStrings strings;
  final bool isGeneratingProxy;
  final VoidCallback onAdd;
  final VoidCallback onRelink;
  final VoidCallback onGenerateProxy;

  Future<void> _showAssetContextMenu(
      BuildContext context, Offset globalPos) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPos & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (!asset.isMissing)
          buildVexumiPopupMenuItem(
            value: 'add',
            icon: FluentIcons.add_20_regular,
            label: strings.addToTimeline,
          ),
        if (asset.isMissing)
          buildVexumiPopupMenuItem(
            value: 'relink',
            icon: FluentIcons.link_20_regular,
            label: strings.relink,
          ),
        if (asset.type == MediaAssetType.video && !asset.isMissing)
          buildVexumiPopupMenuItem(
            value: 'proxy',
            icon: FluentIcons.top_speed_20_regular,
            label: strings.generateProxy,
          ),
      ],
    );
    switch (selected) {
      case 'add':
        onAdd();
      case 'relink':
        onRelink();
      case 'proxy':
        onGenerateProxy();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final thumbFile =
        asset.thumbnailPath != null ? File(asset.thumbnailPath!) : null;
    final hasThumb = thumbFile != null && thumbFile.existsSync();
    final hasProxy =
        asset.proxyPath != null && File(asset.proxyPath!).existsSync();

    final card = Material(
      color: c.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(
          color: asset.isMissing ? c.danger : c.borderSubtle,
        ),
      ),
      clipBehavior: Clip.antiAlias,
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
                    color: c.background,
                    child: Icon(
                      switch (asset.type) {
                        MediaAssetType.audio =>
                          FluentIcons.music_note_2_24_regular,
                        MediaAssetType.image => FluentIcons.image_24_regular,
                        MediaAssetType.video => FluentIcons.video_24_regular,
                      },
                      color: c.textMuted,
                      size: 28,
                    ),
                  ),
                Positioned(
                  left: 4,
                  bottom: 4,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      formatShortDuration(asset.durationUs),
                      style: const TextStyle(fontSize: 10, color: Colors.white),
                    ),
                  ),
                ),
                if (asset.type == MediaAssetType.video && !asset.isMissing)
                  Positioned(
                    left: 4,
                    top: 4,
                    child: Material(
                      color: hasProxy
                          ? c.primary.withValues(alpha: 0.85)
                          : Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(4),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: (hasProxy || isGeneratingProxy)
                            ? null
                            : onGenerateProxy,
                        child: Tooltip(
                          message: strings.generateProxy,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 2),
                            child: isGeneratingProxy
                                ? const SizedBox(
                                    width: 10,
                                    height: 10,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 1.5, color: Colors.white),
                                  )
                                : Text(
                                    hasProxy ? 'PXY' : 'HD',
                                    style: TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.w700,
                                      color: hasProxy
                                          ? c.onPrimary
                                          : Colors.white70,
                                    ),
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  right: 4,
                  top: 4,
                  child: Material(
                    color: asset.isMissing ? c.danger : c.primary,
                    borderRadius: BorderRadius.circular(6),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      hoverColor: c.selectedHoverOverlay,
                      highlightColor: c.selectedPressedOverlay,
                      onTap: asset.isMissing ? onRelink : onAdd,
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: Icon(
                          asset.isMissing
                              ? FluentIcons.link_dismiss_20_regular
                              : FluentIcons.add_16_regular,
                          size: 15,
                          color: asset.isMissing ? Colors.white : c.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            child: Text(
              asset.isMissing
                  ? '${strings.missingFile}: ${asset.name}'
                  : asset.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: asset.isMissing ? c.danger : c.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );

    if (asset.isMissing) {
      return GestureDetector(
        onSecondaryTapUp: (d) =>
            _showAssetContextMenu(context, d.globalPosition),
        child: InkWell(onTap: onRelink, child: card),
      );
    }

    return Draggable<MediaAsset>(
      data: asset,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Transform.translate(
        offset: const Offset(-65, -42),
        child: Material(
          color: Colors.transparent,
          child: SizedBox(
            width: 130,
            height: 85,
            child: Opacity(opacity: 0.88, child: card),
          ),
        ),
      ),
      child: GestureDetector(
        onDoubleTap: onAdd,
        onSecondaryTapUp: (d) =>
            _showAssetContextMenu(context, d.globalPosition),
        child: card,
      ),
    );
  }
}

class _TransitionOptionCard extends StatelessWidget {
  const _TransitionOptionCard({
    required this.title,
    required this.enabled,
    required this.onTap,
  });

  final String title;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Card(
      color: c.surfaceElevated,
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(FluentIcons.video_switch_20_regular, color: c.secondary),
        title: Text(title, style: const TextStyle(fontSize: 13)),
        enabled: enabled,
        onTap: enabled ? onTap : null,
      ),
    );
  }
}
