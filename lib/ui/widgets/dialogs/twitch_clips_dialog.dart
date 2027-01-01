import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../ai/ai_models.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../integrations/platform_integrations_service.dart';
import '../../../state/settings_provider.dart';

class TwitchClipsDialog extends ConsumerStatefulWidget {
  const TwitchClipsDialog({super.key});

  @override
  ConsumerState<TwitchClipsDialog> createState() => _TwitchClipsDialogState();
}

class _TwitchClipsDialogState extends ConsumerState<TwitchClipsDialog> {
  String? _selectedVodId;
  int _clipCount = 5;
  int _clipDurationSec = 30;
  TargetAspectPreset _aspectRatio = TargetAspectPreset.vertical9x16;
  final AutoEditStyle _clipStyle = AutoEditStyle.gamingHighlight;
  String _subLanguage = 'ru';

  Future<void> _pickLocalStreamFile() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Stream Recording (MP4, MKV, MOV, FLV, TS)',
          extensions: ['mp4', 'mkv', 'mov', 'flv', 'ts', 'webm'],
        ),
      ],
    );
    if (file != null) {
      final vod = await ref
          .read(platformIntegrationsProvider.notifier)
          .registerLocalStreamRecording(file.path);
      if (vod != null && mounted) {
        setState(() => _selectedVodId = vod.id);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final integrations = ref.watch(platformIntegrationsProvider);
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final isRu = s.isRu;
    final c = VexumiColors.of(context);

    final vods = integrations.twitchVods;
    final selectedVod = vods
            .where((v) => v.id == _selectedVodId)
            .firstOrNull ??
        vods.firstOrNull;

    return Dialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
        side: BorderSide(color: c.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860, maxHeight: 720),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Title bar
            Container(
              height: 54,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Icon(FluentIcons.live_20_regular,
                      color: c.primary, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      isRu
                          ? 'Создать клипы из стрима (Twitch → AI Clips)'
                          : 'Create Clips from Stream (Twitch → AI Clips)',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  if (integrations.twitch.connected)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: c.primaryMuted,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        'Twitch: ${integrations.twitch.username ?? "Connected"}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.primary,
                        ),
                      ),
                    ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(FluentIcons.dismiss_20_regular, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),

            if (integrations.errorBanner != null)
              Container(
                margin: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: c.danger.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: c.danger),
                ),
                child: Row(
                  children: [
                    Icon(FluentIcons.warning_16_regular,
                        color: c.danger, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        integrations.errorBanner!,
                        style: TextStyle(fontSize: 12, color: c.textPrimary),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(FluentIcons.dismiss_16_regular, size: 14),
                      onPressed: () => ref
                          .read(platformIntegrationsProvider.notifier)
                          .clearError(),
                    ),
                  ],
                ),
              ),

            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Left Column: Stream Source & AI Parameters
                  SizedBox(
                    width: 310,
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        border: Border(right: BorderSide(color: c.borderSubtle)),
                      ),
                      child: ListView(
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  isRu ? '1. Источник стрима' : '1. Stream Source',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: _pickLocalStreamFile,
                                icon: const Icon(
                                    FluentIcons.folder_open_16_regular,
                                    size: 15),
                                label: Text(
                                  isRu ? 'Файл VOD' : 'Local VOD',
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          if (vods.isEmpty)
                            Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: c.surfaceElevated,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: c.borderSubtle),
                              ),
                              child: Column(
                                children: [
                                  Icon(FluentIcons.video_24_regular,
                                      size: 26, color: c.textMuted),
                                  const SizedBox(height: 8),
                                  Text(
                                    isRu
                                        ? 'Выберите локальную запись стрима (OBS / Twitch VOD) или подключите аккаунт Twitch в Настройках.'
                                        : 'Select a local stream recording (OBS / Twitch VOD) or connect your Twitch account in Settings.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  OutlinedButton.icon(
                                    onPressed: _pickLocalStreamFile,
                                    icon: const Icon(
                                        FluentIcons.add_16_regular,
                                        size: 15),
                                    label: Text(isRu
                                        ? 'Выбрать запись стрима'
                                        : 'Select Stream File'),
                                  ),
                                ],
                              ),
                            )
                          else
                            ...vods.map((vod) {
                              final isSelected = selectedVod?.id == vod.id;
                              return Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Material(
                                  color: isSelected
                                      ? c.primaryMuted
                                      : c.surfaceElevated,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8),
                                    side: BorderSide(
                                      color: isSelected ? c.primary : c.border,
                                    ),
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () =>
                                        setState(() => _selectedVodId = vod.id),
                                    child: Padding(
                                      padding: const EdgeInsets.all(10),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            vod.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            '${vod.formattedDuration} • ${vod.gameName}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: c.textSecondary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }),

                          const SizedBox(height: 14),
                          const Divider(height: 1),
                          const SizedBox(height: 12),
                          Text(
                            isRu
                                ? '2. Параметры ИИ-нарезки'
                                : '2. AI Clipping Settings',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  isRu
                                      ? 'Количество: $_clipCount'
                                      : 'Clip count: $_clipCount',
                                  style: TextStyle(
                                      fontSize: 12, color: c.textPrimary),
                                ),
                              ),
                              SizedBox(
                                width: 120,
                                child: Slider(
                                  value: _clipCount.toDouble(),
                                  min: 1,
                                  max: 10,
                                  divisions: 9,
                                  onChanged: (v) =>
                                      setState(() => _clipCount = v.round()),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          DropdownButtonFormField<int>(
                            initialValue: _clipDurationSec,
                            decoration: InputDecoration(
                              labelText: isRu
                                  ? 'Длительность клипа'
                                  : 'Clip Duration',
                            ),
                            items: const [
                              DropdownMenuItem(
                                  value: 15, child: Text('15 sec')),
                              DropdownMenuItem(
                                  value: 30, child: Text('30 sec')),
                              DropdownMenuItem(
                                  value: 60, child: Text('60 sec')),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                setState(() => _clipDurationSec = v);
                              }
                            },
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<TargetAspectPreset>(
                            initialValue: _aspectRatio,
                            decoration: InputDecoration(
                              labelText: isRu ? 'Формат кадра' : 'Aspect Ratio',
                            ),
                            items: const [
                              DropdownMenuItem(
                                value: TargetAspectPreset.vertical9x16,
                                child: Text('9:16 (TikTok / Shorts)'),
                              ),
                              DropdownMenuItem(
                                value: TargetAspectPreset.square1x1,
                                child: Text('1:1 (Square)'),
                              ),
                              DropdownMenuItem(
                                value: TargetAspectPreset.landscape16x9,
                                child: Text('16:9 (YouTube / Twitch)'),
                              ),
                            ],
                            onChanged: (v) {
                              if (v != null) setState(() => _aspectRatio = v);
                            },
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<String>(
                            initialValue: _subLanguage,
                            decoration: InputDecoration(
                              labelText:
                                  isRu ? 'Язык субтитров' : 'Subtitle Language',
                            ),
                            items: const [
                              DropdownMenuItem(
                                  value: 'ru', child: Text('Русский (RU)')),
                              DropdownMenuItem(
                                  value: 'en', child: Text('English (EN)')),
                            ],
                            onChanged: (v) {
                              if (v != null) setState(() => _subLanguage = v);
                            },
                          ),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            onPressed: selectedVod == null ||
                                    integrations.isAnalyzingStream
                                ? null
                                : () {
                                    ref
                                        .read(platformIntegrationsProvider
                                            .notifier)
                                        .generateClipsFromStream(
                                          vod: selectedVod,
                                          config: AutoClipConfig(
                                            targetClipCount: _clipCount,
                                            preferredDurationSec:
                                                _clipDurationSec,
                                            aspectPreset: _aspectRatio,
                                            style: _clipStyle,
                                            subtitleLanguage: _subLanguage,
                                          ),
                                          isRu: isRu,
                                        );
                                  },
                            icon: const Icon(FluentIcons.sparkle_20_regular,
                                size: 17),
                            label: Text(
                              isRu
                                  ? 'Найти лучшие моменты'
                                  : 'Find Stream Highlights',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // Right Column: Proposed Clips List
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Text(
                                isRu
                                    ? 'Предложенные ИИ-клипы (${integrations.clipProposals.length})'
                                    : 'Proposed AI Clips (${integrations.clipProposals.length})',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                ),
                              ),
                              const Spacer(),
                              if (integrations.isAnalyzingStream)
                                SizedBox(
                                  width: 140,
                                  child: LinearProgressIndicator(
                                    value: integrations.streamAnalysisProgress,
                                    color: c.primary,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Expanded(
                            child: integrations.clipProposals.isEmpty
                                ? Center(
                                    child: Text(
                                      isRu
                                          ? 'Выберите запись стрима слева и нажмите «Найти лучшие моменты».\nЗдесь появятся карточки клипов с таймкодами, причиной выбора и кнопками Принять / Отклонить / Редактировать.'
                                          : 'Select a stream recording on the left and click "Find Stream Highlights".\nClip cards with timecodes, highlight reasons, and Accept / Reject / Edit actions will appear here.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: c.textSecondary,
                                        height: 1.4,
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    itemCount:
                                        integrations.clipProposals.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(height: 10),
                                    itemBuilder: (ctx, i) {
                                      final pItem =
                                          integrations.clipProposals[i];
                                      return _ProposalCard(
                                        proposal: pItem,
                                        isRu: isRu,
                                        onAccept: () => ref
                                            .read(platformIntegrationsProvider
                                                .notifier)
                                            .acceptOrEditProposal(
                                              pItem,
                                              openInEditor: false,
                                            ),
                                        onEdit: () async {
                                          final nav = Navigator.of(context);
                                          await ref
                                              .read(platformIntegrationsProvider
                                                  .notifier)
                                              .acceptOrEditProposal(
                                                pItem,
                                                openInEditor: true,
                                              );
                                          if (mounted) nav.pop();
                                        },
                                        onReject: () => ref
                                            .read(platformIntegrationsProvider
                                                .notifier)
                                            .rejectProposal(pItem.id),
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProposalCard extends StatelessWidget {
  const _ProposalCard({
    required this.proposal,
    required this.isRu,
    required this.onAccept,
    required this.onEdit,
    required this.onReject,
  });

  final StreamClipProposal proposal;
  final bool isRu;
  final VoidCallback onAccept;
  final VoidCallback onEdit;
  final VoidCallback onReject;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final thumbFile = proposal.thumbnailPath != null
        ? File(proposal.thumbnailPath!)
        : null;
    final hasThumb = thumbFile != null && thumbFile.existsSync();

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surfaceElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: switch (proposal.status) {
            ProposalStatus.accepted => c.success,
            ProposalStatus.rejected => c.danger.withValues(alpha: 0.5),
            ProposalStatus.pending => c.border,
          },
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: 96,
              height: 60,
              child: hasThumb
                  ? Image.file(
                      thumbFile,
                      fit: BoxFit.cover,
                      cacheWidth: 192,
                      cacheHeight: 120,
                    )
                  : Container(
                      color: c.surface,
                      child: Icon(
                        FluentIcons.video_clip_24_regular,
                        color: c.primary,
                        size: 24,
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        proposal.title,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: c.primaryMuted,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${(proposal.confidence * 100).round()}% AI Score',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${proposal.timecodeRangeLabel} (${formatShortDuration(proposal.durationUs)}) • ${proposal.reason}',
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: onAccept,
                      icon: Icon(
                        proposal.status == ProposalStatus.accepted
                            ? FluentIcons.checkmark_16_filled
                            : FluentIcons.add_16_regular,
                        size: 14,
                      ),
                      label: Text(
                        proposal.status == ProposalStatus.accepted
                            ? (isRu ? 'Сохранено в проекты' : 'Saved to Projects')
                            : (isRu ? 'Принять' : 'Accept'),
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: onEdit,
                      icon: const Icon(FluentIcons.edit_16_regular, size: 14),
                      label: Text(
                        isRu ? 'Редактировать' : 'Edit in Studio',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                    if (proposal.status != ProposalStatus.rejected)
                      TextButton.icon(
                        onPressed: onReject,
                        icon: Icon(FluentIcons.dismiss_16_regular,
                            size: 14, color: c.danger),
                        label: Text(
                          isRu ? 'Отклонить' : 'Reject',
                          style: TextStyle(fontSize: 11.5, color: c.danger),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
