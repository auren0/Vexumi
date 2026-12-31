import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../ai/ai_models.dart';
import '../../../ai/vexumi_ai_service.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/effects.dart';
import '../../../domain/models/media_asset.dart';
import '../../../domain/models/vertical_video.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/compact_switch_tile.dart';
import '../dialogs/vertical_video_studio.dart';

class VexumiAiPanel extends ConsumerStatefulWidget {
  const VexumiAiPanel({super.key});

  @override
  ConsumerState<VexumiAiPanel> createState() => _VexumiAiPanelState();
}

class _VexumiAiPanelState extends ConsumerState<VexumiAiPanel> {
  final TextEditingController _promptCtrl = TextEditingController();
  int _selectedSubTab = 0; // 0 = Prompt & Plan, 1 = Auto Clips, 2 = Reframe & Audio

  // Auto Clips configuration state
  int _clipCount = 3;
  int _clipDurationSec = 30;
  TargetAspectPreset _aspectRatio = TargetAspectPreset.vertical9x16;
  AutoEditStyle _clipStyle = AutoEditStyle.gamingHighlight;
  HighlightFocus _highlightFocus = HighlightFocus.all;
  String _subLanguage = 'ru';
  bool _addSubtitles = true;
  bool _addMusic = true;
  bool _removePauses = true;
  bool _includeWebcamOverlay = true;
  ReframeLayoutTemplate _reframeTemplate =
      ReframeLayoutTemplate.gameWithWebcam;

  // Subtitle style state
  SubtitleStylePreset _subStylePreset = SubtitleStylePreset.shortsKaraokeCyan;
  bool _subWordHighlight = true;
  TextAnimationPreset _subAnimation = TextAnimationPreset.wordHighlight;

  @override
  void dispose() {
    _promptCtrl.dispose();
    super.dispose();
  }

  void _submitPrompt() {
    final text = _promptCtrl.text.trim();
    if (text.isEmpty) return;
    ref.read(vexumiAiProvider.notifier).submitNaturalLanguagePrompt(text);
  }

  @override
  Widget build(BuildContext context) {
    final aiState = ref.watch(vexumiAiProvider);
    final projState = ref.watch(projectProvider
        .select(ref.read(projectProvider.notifier).settledState));
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final isRu = s.isRu;
    final c = VexumiColors.of(context);

    return Container(
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: c.border)),
      ),
      child: Material(
        color: c.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          // Header
          Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: c.surfaceElevated,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: [
                Icon(FluentIcons.sparkle_20_filled, size: 17, color: c.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Vexumi AI',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: c.primaryMuted,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    aiState.providerKind == AiProviderKind.localEngine
                        ? (isRu ? 'Правила (offline)' : 'Rules (offline)')
                        : aiState.providerKind.name.toUpperCase(),
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: c.primary,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // Sub-navigation tabs
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.borderSubtle)),
            ),
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: const Icon(FluentIcons.chat_sparkle_20_regular,
                      size: 15),
                  label: Text(
                    isRu ? 'Ассистент' : 'Assistant',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
                ButtonSegment(
                  value: 1,
                  icon: const Icon(FluentIcons.video_clip_20_regular, size: 15),
                  label: Text(
                    isRu ? 'Авто-клипы' : 'Auto Clips',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
                ButtonSegment(
                  value: 2,
                  icon: const Icon(FluentIcons.crop_20_regular, size: 15),
                  label: Text(
                    isRu ? 'Кадр и Звук' : 'Reframe & Audio',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
              selected: {_selectedSubTab},
              onSelectionChanged: (sel) =>
                  setState(() => _selectedSubTab = sel.first),
            ),
          ),

          // Active Job Progress Banner
          ...aiState.jobs
              .where((j) => j.status == AiJobStatus.running)
              .map((job) => Container(
                    margin: const EdgeInsets.fromLTRB(10, 8, 10, 0),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.primaryMuted,
                      borderRadius: BorderRadius.circular(8),
                      border:
                          Border.all(color: c.primary.withValues(alpha: 0.5)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: c.primary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                job.title,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 24),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                              ),
                              onPressed: () => ref
                                  .read(vexumiAiProvider.notifier)
                                  .cancelJob(job.id),
                              child: Text(
                                s.cancel,
                                style: TextStyle(fontSize: 11, color: c.danger),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: job.progress.clamp(0.0, 1.0),
                          color: c.primary,
                          backgroundColor: c.surface,
                        ),
                      ],
                    ),
                  )),

          if (aiState.notice != null)
            Container(
              margin: const EdgeInsets.fromLTRB(10, 8, 10, 0),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.warning.withValues(alpha: 0.65)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(FluentIcons.warning_20_regular, size: 17, color: c.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      aiState.notice!,
                      style: TextStyle(fontSize: 11, color: c.textPrimary),
                    ),
                  ),
                  Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      hoverColor: c.hoverOverlay,
                      highlightColor: c.pressedOverlay,
                      focusColor: c.focusOverlay,
                      onTap: () =>
                          ref.read(vexumiAiProvider.notifier).clearNotice(),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          FluentIcons.dismiss_16_regular,
                          size: 15,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

          Expanded(
            child: switch (_selectedSubTab) {
              0 => _buildAssistantTab(context, aiState, projState, s, c),
              1 => _buildAutoClipsTab(context, aiState, projState, s, c),
              _ => _buildReframeAndAudioTab(context, aiState, projState, s, c),
            },
          ),
        ],
      ),
      ),
    );
  }

  Widget _buildAssistantTab(
    BuildContext context,
    VexumiAiState aiState,
    ProjectState projState,
    AppStrings s,
    VexumiPalette c,
  ) {
    final isRu = s.isRu;
    final quickPrompts = isRu
        ? const [
            'Найди смешные моменты, сделай три вертикальных клипа по 30 секунд, добавь субтитры и расположи вебкамеру сверху',
            'Сделай 5 вертикальных клипов для TikTok с субтитрами',
            'Удали тишину и паузы, оставь только интересные моменты',
            'Подготовь вертикальный клип 9:16 с веб-камерой сверху',
            'Добавь динамичные субтитры и фоновую музыку с приглушением',
          ]
        : const [
            'Find funny moments, create three 30-second vertical clips, add subtitles and place webcam on top',
            'Create 5 vertical clips for TikTok with subtitles',
            'Remove silence and pauses, keep only highlights',
            'Prepare a 9:16 vertical clip with webcam on top',
            'Add dynamic subtitles and background music with speech ducking',
          ];

    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Text(
          isRu
              ? 'Опишите задачу на естественном языке — Vexumi AI составит план действий и покажет предпросмотр перед изменением таймлайна.'
              : 'Describe your editing goal in natural language — Vexumi AI will build an action plan and preview before modifying the timeline.',
          style: TextStyle(fontSize: 11.5, color: c.textSecondary, height: 1.35),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _promptCtrl,
          minLines: 2,
          maxLines: 4,
          style: TextStyle(fontSize: 12.5, color: c.textPrimary),
          decoration: InputDecoration(
            hintText: isRu
                ? 'Например: «Сделай 5 клипов для TikTok с субтитрами и удали паузы»...'
                : 'E.g. "Create 5 TikTok clips with subtitles and remove silence"...',
            contentPadding: const EdgeInsets.all(10),
          ),
          onSubmitted: (_) => _submitPrompt(),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          onPressed: _submitPrompt,
          icon: const Icon(FluentIcons.sparkle_20_regular, size: 16),
          label: Text(
            isRu ? 'Сформировать план действий' : 'Build AI Action Plan',
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(height: 12),

        // Pending Action Plan Confirmation Card
        if (aiState.pendingPlan != null) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surfaceElevated,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.primary, width: 1.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(FluentIcons.task_list_square_ltr_20_regular,
                        size: 18, color: c.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isRu
                            ? 'Предпросмотр плана действий ИИ'
                            : 'AI Action Plan Preview',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  isRu
                      ? aiState.pendingPlan!.summaryRu
                      : aiState.pendingPlan!.summaryEn,
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                ),
                const SizedBox(height: 8),
                ...(isRu
                        ? aiState.pendingPlan!.stepsRu
                        : aiState.pendingPlan!.stepsEn)
                    .map(
                  (stepText) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(FluentIcons.checkmark_circle_16_regular,
                            size: 15, color: c.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            stepText,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => ref
                            .read(vexumiAiProvider.notifier)
                            .dismissPendingPlan(),
                        child: Text(s.cancel),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => ref
                            .read(vexumiAiProvider.notifier)
                            .confirmAndExecutePendingPlan(),
                        icon: const Icon(FluentIcons.play_16_filled, size: 14),
                        label: Text(isRu ? 'Выполнить' : 'Execute'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],

        Text(
          isRu ? 'Быстрые сценарии' : 'Quick Prompts',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: c.textSecondary,
          ),
        ),
        const SizedBox(height: 6),
        ...quickPrompts.map(
          (pText) => Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Material(
              color: c.surfaceElevated,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
                side: BorderSide(color: c.borderSubtle),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () {
                  _promptCtrl.text = pText;
                  _submitPrompt();
                },
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      Icon(FluentIcons.lightbulb_16_regular,
                          size: 15, color: c.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          pText,
                          style:
                              TextStyle(fontSize: 11.5, color: c.textPrimary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),

        const SizedBox(height: 12),
        const Divider(height: 1),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                isRu ? 'Анализ текущего видео' : 'Current Video Analysis',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
            ),
            OutlinedButton.icon(
              onPressed: () {
                final videoAsset = projState.project.assets
                    .where((a) => a.type == MediaAssetType.video)
                    .firstOrNull;
                if (videoAsset != null) {
                  ref.read(vexumiAiProvider.notifier).analyzeVideoAsset(
                        videoAsset,
                        language: _subLanguage,
                        forceRefresh: true,
                      );
                }
              },
              icon: const Icon(FluentIcons.pulse_20_regular, size: 15),
              label: Text(
                isRu ? 'Анализировать' : 'Analyze',
                style: const TextStyle(fontSize: 11.5),
              ),
            ),
          ],
        ),
        if (aiState.lastAnalysis != null) ...[
          const SizedBox(height: 8),
          Text(
            isRu
                ? 'Найдено лучших моментов: ${aiState.lastAnalysis!.highlights.length} • Пауз: ${aiState.lastAnalysis!.pauses.length}'
                : 'Highlights found: ${aiState.lastAnalysis!.highlights.length} • Pauses: ${aiState.lastAnalysis!.pauses.length}',
            style: TextStyle(fontSize: 11.5, color: c.textSecondary),
          ),
          const SizedBox(height: 6),
          ...aiState.lastAnalysis!.highlights.take(5).map(
                (h) => Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  color: c.surfaceElevated,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                    side: BorderSide(color: c.borderSubtle),
                  ),
                  child: ListTile(
                    dense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    title: Text(
                      isRu ? h.titleRu : h.titleEn,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      '${formatTimecode(h.startUs, projState.project.fps)} – ${formatTimecode(h.endUs, projState.project.fps)} • ${(h.confidence * 100).round()}%',
                      style: TextStyle(fontSize: 10.5, color: c.primary),
                    ),
                    trailing: IconButton(
                      tooltip: isRu ? 'Перейти к моменту' : 'Seek to moment',
                      icon: Icon(FluentIcons.play_16_regular,
                          size: 16, color: c.primary),
                      onPressed: () {
                        ref.read(playbackProvider.notifier).seekUs(h.startUs);
                      },
                    ),
                  ),
                ),
              ),
        ],
      ],
    );
  }

  Widget _buildAutoClipsTab(
    BuildContext context,
    VexumiAiState aiState,
    ProjectState projState,
    AppStrings s,
    VexumiPalette c,
  ) {
    final isRu = s.isRu;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Text(
          isRu
              ? 'Автоматическая нарезка длинного видео или стрима на готовые динамичные клипы с поддержкой Undo/Redo.'
              : 'Automatically slice a long video or stream into dynamic clips with full Undo/Redo support.',
          style: TextStyle(fontSize: 11.5, color: c.textSecondary),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                isRu
                    ? 'Количество клипов: $_clipCount'
                    : 'Clip count: $_clipCount',
                style: TextStyle(fontSize: 12, color: c.textPrimary),
              ),
            ),
            SizedBox(
              width: 130,
              child: Slider(
                value: _clipCount.toDouble(),
                min: 1,
                max: 12,
                divisions: 11,
                onChanged: (v) => setState(() => _clipCount = v.round()),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        DropdownButtonFormField<int>(
          isExpanded: true,
          initialValue: _clipDurationSec,
          decoration: InputDecoration(
            labelText: isRu ? 'Длительность клипа' : 'Target Duration',
          ),
          items: const [
            DropdownMenuItem(value: 15, child: Text('15 sec (Shorts / TikTok)')),
            DropdownMenuItem(value: 30, child: Text('30 sec (Standard Clip)')),
            DropdownMenuItem(value: 60, child: Text('60 sec (Extended Story)')),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _clipDurationSec = v);
          },
        ),
        const SizedBox(height: 10),
        DropdownButtonFormField<TargetAspectPreset>(
          isExpanded: true,
          initialValue: _aspectRatio,
          decoration: InputDecoration(
            labelText: isRu ? 'Соотношение сторон' : 'Aspect Ratio',
          ),
          items: [
            DropdownMenuItem(
              value: TargetAspectPreset.vertical9x16,
              child: Text(isRu
                  ? '9:16 Вертикальное (TikTok/Shorts)'
                  : '9:16 Vertical (TikTok/Shorts)'),
            ),
            DropdownMenuItem(
              value: TargetAspectPreset.square1x1,
              child: Text(isRu ? '1:1 Квадратное' : '1:1 Square'),
            ),
            DropdownMenuItem(
              value: TargetAspectPreset.landscape16x9,
              child: Text(isRu
                  ? '16:9 Горизонтальное (YouTube)'
                  : '16:9 Horizontal (YouTube)'),
            ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _aspectRatio = v);
          },
        ),
        const SizedBox(height: 10),
        DropdownButtonFormField<AutoEditStyle>(
          isExpanded: true,
          initialValue: _clipStyle,
          decoration: InputDecoration(
            labelText: isRu ? 'Стиль монтажа' : 'Editing Style',
          ),
          items: [
            DropdownMenuItem(
              value: AutoEditStyle.gamingHighlight,
              child: Text(
                  isRu ? 'Игровой (Gaming Highlights)' : 'Gaming Highlights'),
            ),
            DropdownMenuItem(
              value: AutoEditStyle.dynamicCut,
              child: Text(
                  isRu ? 'Динамичный (Быстрые склейки)' : 'Dynamic Fast Cuts'),
            ),
            DropdownMenuItem(
              value: AutoEditStyle.podcastClean,
              child: Text(
                  isRu ? 'Разговорный / Подкаст' : 'Conversational / Podcast'),
            ),
            DropdownMenuItem(
              value: AutoEditStyle.calmNarrative,
              child: Text(isRu ? 'Спокойный нарратив' : 'Calm Narrative'),
            ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _clipStyle = v);
          },
        ),
        const SizedBox(height: 10),
        DropdownButtonFormField<HighlightFocus>(
          isExpanded: true,
          initialValue: _highlightFocus,
          decoration: InputDecoration(
            labelText: isRu ? 'Фокус поиска моментов' : 'Highlight Focus',
          ),
          items: [
            DropdownMenuItem(
              value: HighlightFocus.all,
              child: Text(isRu ? 'Все лучшие моменты' : 'All Top Highlights'),
            ),
            DropdownMenuItem(
              value: HighlightFocus.funny,
              child: Text(
                  isRu ? 'Смешные моменты и реакции' : 'Funny Moments & Reactions'),
            ),
            DropdownMenuItem(
              value: HighlightFocus.gaming,
              child: Text(isRu ? 'Игровые хайлайты и клатчи' : 'Gaming Clutches'),
            ),
            DropdownMenuItem(
              value: HighlightFocus.emotional,
              child: Text(isRu ? 'Эмоциональные всплески' : 'Emotional Peaks'),
            ),
            DropdownMenuItem(
              value: HighlightFocus.narrative,
              child: Text(isRu ? 'Ключевые мысли и хуки' : 'Narrative Hooks'),
            ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _highlightFocus = v);
          },
        ),
        const SizedBox(height: 10),
        CompactSwitchTile(
          outlined: false,
          title: isRu ? 'Автоматические субтитры' : 'Automatic Subtitles',
          value: _addSubtitles,
          onChanged: (v) => setState(() => _addSubtitles = v),
        ),
        const SizedBox(height: 4),
        CompactSwitchTile(
          outlined: false,
          title: isRu
                ? 'Выделить веб-камеру на верхний слой (Webcam Layer)'
                : 'Include Webcam Overlay Layer',
          value: _includeWebcamOverlay,
          onChanged: (v) => setState(() => _includeWebcamOverlay = v),
        ),
        const SizedBox(height: 4),
        CompactSwitchTile(
          outlined: false,
          title: isRu ? 'Удалять тишину и длинные паузы' : 'Remove Silence & Pauses',
          value: _removePauses,
          onChanged: (v) => setState(() => _removePauses = v),
        ),
        const SizedBox(height: 4),
        CompactSwitchTile(
          outlined: false,
          title: isRu
                ? 'Фоновая музыка CC0 + авто-приглушение (Ducking)'
                : 'CC0 Background Music + Auto Speech Ducking',
          value: _addMusic,
          onChanged: (v) => setState(() => _addMusic = v),
        ),
        const SizedBox(height: 10),
        FilledButton.icon(
          onPressed: () {
            final videoAsset = projState.project.assets
                .where((a) => a.type == MediaAssetType.video)
                .firstOrNull;
            if (videoAsset != null) {
              ref.read(vexumiAiProvider.notifier).runAutoClipsPipeline(
                    asset: videoAsset,
                    config: AutoClipConfig(
                      targetClipCount: _clipCount,
                      preferredDurationSec: _clipDurationSec,
                      aspectPreset: _aspectRatio,
                      style: _clipStyle,
                      highlightFocus: _highlightFocus,
                      subtitleLanguage: _subLanguage,
                      generateSubtitles: _addSubtitles,
                      subtitleStylePreset: _subStylePreset,
                      addBackgroundMusic: _addMusic,
                      removeLongPauses: _removePauses,
                      includeWebcamOverlay: _includeWebcamOverlay,
                    ),
                  );
            } else {
              ref
                  .read(vexumiAiProvider.notifier)
                  .applySubtitlesToCurrentProject(language: _subLanguage);
            }
          },
          icon: const Icon(FluentIcons.wand_20_regular, size: 17),
          label: Text(
            isRu ? 'Сгенерировать авто-клипы' : 'Generate Auto Clips',
          ),
        ),
        if (aiState.pendingAutoClips.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: c.surfaceElevated,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.primary),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  isRu
                      ? 'Кандидаты (${aiState.pendingAutoClips.where((x) => x.selected).length} выбрано)'
                      : 'Candidates (${aiState.pendingAutoClips.where((x) => x.selected).length} selected)',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  isRu
                      ? 'Проверьте фрагменты перед добавлением на таймлайн. Длительность можно изменить.'
                      : 'Review each fragment before adding it to the timeline. Duration is editable.',
                  style: TextStyle(fontSize: 10.5, color: c.textSecondary),
                ),
                const SizedBox(height: 6),
                ...aiState.pendingAutoClips.asMap().entries.map((entry) {
                  final i = entry.key;
                  final candidate = entry.value;
                  final seconds = (candidate.durationUs / 1000000).round();
                  final reason = isRu
                      ? candidate.highlight.reasonRu
                      : candidate.highlight.reasonEn;
                  return Card(
                    margin: const EdgeInsets.only(bottom: 5),
                    color: c.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                      side: BorderSide(color: c.borderSubtle),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 5),
                      child: Row(
                        children: [
                          Checkbox(
                            value: candidate.selected,
                            onChanged: (v) => ref
                                .read(vexumiAiProvider.notifier)
                                .toggleAutoClipCandidate(i, v ?? false),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${formatTimecode(candidate.highlight.startUs, projState.project.fps)} • ${(candidate.highlight.shortSuitability * 100).round()}%',
                                  style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: c.primary),
                                ),
                                Text(
                                  candidate.highlight.transcriptExcerpt
                                          .trim()
                                          .isEmpty
                                      ? (isRu
                                          ? candidate.highlight.titleRu
                                          : candidate.highlight.titleEn)
                                      : candidate.highlight.transcriptExcerpt,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 10.5, color: c.textPrimary),
                                ),
                                if (reason.isNotEmpty)
                                  Text(
                                    reason,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                if (aiState.pendingAutoClipAsset case final asset?)
                                  TextButton(
                                    onPressed: () => showVerticalVideoStudio(
                                      context, ref,
                                      asset: asset,
                                      inUs: candidate.highlight.startUs,
                                      outUs: candidate.highlight.startUs + candidate.durationUs,
                                      layoutPreset: aiState.pendingAutoClipConfig?.includeWebcamOverlay == true
                                          ? VerticalLayoutPreset.webcamTop
                                          : null,
                                    ),
                                    child: const Text('Vertical Video Studio', overflow: TextOverflow.ellipsis),
                                  ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '-5s',
                            iconSize: 14,
                            constraints: const BoxConstraints.tightFor(
                                width: 26, height: 26),
                            onPressed: seconds <= 2
                                ? null
                                : () => ref
                                    .read(vexumiAiProvider.notifier)
                                    .setAutoClipCandidateDuration(
                                        i, (seconds - 5) * 1000000),
                            icon: const Icon(FluentIcons.subtract_16_regular),
                          ),
                          Text('${seconds}s',
                              style: TextStyle(
                                  fontSize: 10.5, color: c.textSecondary)),
                          IconButton(
                            tooltip: '+5s',
                            iconSize: 14,
                            constraints: const BoxConstraints.tightFor(
                                width: 26, height: 26),
                            onPressed: seconds >= 60
                                ? null
                                : () => ref
                                    .read(vexumiAiProvider.notifier)
                                    .setAutoClipCandidateDuration(
                                        i, (seconds + 5) * 1000000),
                            icon: const Icon(FluentIcons.add_16_regular),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => ref
                            .read(vexumiAiProvider.notifier)
                            .discardAutoClipCandidates(),
                        child: Text(isRu ? 'Отклонить' : 'Discard'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: aiState.pendingAutoClips
                                .any((x) => x.selected)
                            ? () => ref
                                .read(vexumiAiProvider.notifier)
                                .applyPendingAutoClips()
                            : null,
                        icon: const Icon(FluentIcons.checkmark_16_filled,
                            size: 14),
                        label:
                            Text(isRu ? 'Добавить выбранные' : 'Add selected'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildReframeAndAudioTab(
    BuildContext context,
    VexumiAiState aiState,
    ProjectState projState,
    AppStrings s,
    VexumiPalette c,
  ) {
    final isRu = s.isRu;
    final webcamCfg = aiState.webcamConfig;
    final aiNotifier = ref.read(vexumiAiProvider.notifier);

    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Text(
          isRu ? 'Умное кадрирование (Smart Reframing)' : 'Smart Reframing',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<ReframeLayoutTemplate>(
          isExpanded: true,
          initialValue: _reframeTemplate,
          decoration: InputDecoration(
            labelText: isRu
                ? 'Шаблон компоновки для стримов'
                : 'Stream Layout Template',
          ),
          items: [
            DropdownMenuItem(
              value: ReframeLayoutTemplate.autoTrackSubject,
              child: Text(isRu
                  ? 'Центральное кадрирование (без трекинга)'
                  : 'Center Crop (no tracking)'),
            ),
            DropdownMenuItem(
              value: ReframeLayoutTemplate.gameOnly,
              child: Text(isRu
                  ? 'Только игра (Центр 9:16)'
                  : 'Gameplay Only (Center 9:16)'),
            ),
            DropdownMenuItem(
              value: ReframeLayoutTemplate.gameWithWebcam,
              child: Text(isRu ? 'Игра + веб-камера' : 'Gameplay + Webcam'),
            ),
            DropdownMenuItem(
              value: ReframeLayoutTemplate.verticalSplitScreen,
              child: Text(isRu
                  ? 'Вертикальный split-screen'
                  : 'Vertical Split-Screen'),
            ),
            DropdownMenuItem(
              value: ReframeLayoutTemplate.pipCorner,
              child: Text(isRu
                  ? 'Игра + Веб-камера в углу (PiP)'
                  : 'Gameplay + Webcam PiP Corner'),
            ),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _reframeTemplate = v);
          },
        ),
        if (_reframeTemplate == ReframeLayoutTemplate.gameWithWebcam ||
            _reframeTemplate == ReframeLayoutTemplate.verticalSplitScreen ||
            _reframeTemplate == ReframeLayoutTemplate.pipCorner) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<WebcamSourceRegionPreset>(
            isExpanded: true,
            initialValue: webcamCfg.sourcePreset,
            decoration: InputDecoration(
              labelText: isRu
                  ? 'Источник области веб-камеры'
                  : 'Webcam Source Region',
            ),
            items: WebcamSourceRegionPreset.values
                .map((p) => DropdownMenuItem(
                      value: p,
                      child: Text(p.label(isRu)),
                    ))
                .toList(),
            onChanged: (v) {
              if (v != null) {
                aiNotifier.setWebcamConfig(webcamCfg.copyWith(
                  sourcePreset: v,
                  allowSingleSourceExtraction:
                      v != WebcamSourceRegionPreset.separateAssetOnly,
                ));
              }
            },
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<WebcamPlacementPreset>(
            isExpanded: true,
            initialValue: webcamCfg.placementPreset,
            decoration: InputDecoration(
              labelText: isRu
                  ? 'Расположение веб-камеры в кадре'
                  : 'Webcam Placement in Frame',
            ),
            items: WebcamPlacementPreset.values
                .map((p) => DropdownMenuItem(
                      value: p,
                      child: Text(p.label(isRu)),
                    ))
                .toList(),
            onChanged: (v) {
              if (v != null) {
                aiNotifier
                    .setWebcamConfig(webcamCfg.copyWith(placementPreset: v));
              }
            },
          ),
          if (webcamCfg.sourcePreset == WebcamSourceRegionPreset.custom) ...[
            const SizedBox(height: 6),
            Text(
              isRu
                  ? 'Ручные границы выреза веб-камеры из кадра:'
                  : 'Manual webcam source crop boundaries:',
              style: TextStyle(fontSize: 11, color: c.textSecondary),
            ),
            Row(
              children: [
                Expanded(
                  child: Slider(
                    value: webcamCfg.customCrop.left.clamp(0.0, 0.85),
                    min: 0.0,
                    max: 0.85,
                    label:
                        'L: ${(webcamCfg.customCrop.left * 100).round()}%',
                    onChanged: (val) => aiNotifier.setWebcamConfig(
                      webcamCfg.copyWith(
                        customCrop: webcamCfg.customCrop.copyWith(left: val),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: webcamCfg.customCrop.top.clamp(0.0, 0.85),
                    min: 0.0,
                    max: 0.85,
                    label: 'T: ${(webcamCfg.customCrop.top * 100).round()}%',
                    onChanged: (val) => aiNotifier.setWebcamConfig(
                      webcamCfg.copyWith(
                        customCrop: webcamCfg.customCrop.copyWith(top: val),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: () => ref
                  .read(vexumiAiProvider.notifier)
                  .applySmartReframing(
                    aspect: TargetAspectPreset.vertical9x16,
                    template: _reframeTemplate,
                  ),
              icon: const Icon(FluentIcons.phone_20_regular, size: 15),
              label: const Text('9:16 Shorts/TikTok'),
            ),
            OutlinedButton.icon(
              onPressed: () => ref
                  .read(vexumiAiProvider.notifier)
                  .applySmartReframing(
                    aspect: TargetAspectPreset.square1x1,
                    template: _reframeTemplate,
                  ),
              icon: const Icon(FluentIcons.square_20_regular, size: 15),
              label: const Text('1:1 Square'),
            ),
            OutlinedButton.icon(
              onPressed: () => ref
                  .read(vexumiAiProvider.notifier)
                  .applySmartReframing(
                    aspect: TargetAspectPreset.landscape16x9,
                    template: _reframeTemplate,
                  ),
              icon: const Icon(FluentIcons.desktop_20_regular, size: 15),
              label: const Text('16:9 YouTube'),
            ),
            OutlinedButton.icon(
              onPressed: () => showVerticalVideoStudio(
                context, ref,
                layoutPreset: switch (_reframeTemplate) {
                  ReframeLayoutTemplate.gameWithWebcam =>
                    webcamCfg.placementPreset == WebcamPlacementPreset.bottomSplit
                        ? VerticalLayoutPreset.webcamBottom
                        : VerticalLayoutPreset.webcamTop,
                  ReframeLayoutTemplate.verticalSplitScreen => VerticalLayoutPreset.splitScreen,
                  ReframeLayoutTemplate.pipCorner => VerticalLayoutPreset.pictureInPicture,
                  _ => VerticalLayoutPreset.fullscreen,
                },
              ),
              icon: const Icon(FluentIcons.phone_20_regular, size: 15),
              label: const Text('Vertical Video Studio'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        const Divider(height: 1),
        const SizedBox(height: 12),

        // Automatic Subtitles Section
        Text(
          isRu
              ? 'Автоматические субтитры (RU / EN)'
              : 'Automatic Subtitles (RU / EN)',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<SubtitleStylePreset>(
          isExpanded: true,
          initialValue: _subStylePreset,
          decoration: InputDecoration(
            labelText:
                isRu ? 'Стилевой пресет субтитров' : 'Subtitle Style Preset',
          ),
          items: SubtitleStylePreset.values
              .map((p) => DropdownMenuItem(
                    value: p,
                    child: Text(p.label(isRu)),
                  ))
              .toList(),
          onChanged: (v) {
            if (v != null) {
              setState(() => _subStylePreset = v);
              aiNotifier.setSubtitleStylePreset(v);
            }
          },
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: _subLanguage,
                decoration: InputDecoration(
                  labelText: isRu ? 'Язык речи' : 'Speech Language',
                ),
                items: const [
                  DropdownMenuItem(value: 'ru', child: Text('Русский (RU)')),
                  DropdownMenuItem(value: 'en', child: Text('English (EN)')),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => _subLanguage = v);
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: DropdownButtonFormField<TextAnimationPreset>(
                isExpanded: true,
                initialValue: _subAnimation,
                decoration: InputDecoration(
                  labelText: isRu ? 'Анимация' : 'Animation',
                ),
                items: const [
                  DropdownMenuItem(
                    value: TextAnimationPreset.popUp,
                    child: Text('Pop Highlight'),
                  ),
                  DropdownMenuItem(
                    value: TextAnimationPreset.wordHighlight,
                    child: Text('Word Highlight'),
                  ),
                  DropdownMenuItem(
                    value: TextAnimationPreset.fadeIn,
                    child: Text('Fade In'),
                  ),
                  DropdownMenuItem(
                    value: TextAnimationPreset.slideUp,
                    child: Text('Slide Up'),
                  ),
                  DropdownMenuItem(
                    value: TextAnimationPreset.none,
                    child: Text('Static'),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => _subAnimation = v);
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        CompactSwitchTile(
          outlined: false,
          title: isRu
                ? 'Подсветка активных слов + обводка текста'
                : 'Active Word Highlight + Stroke Outline',
          value: _subWordHighlight,
          onChanged: (v) => setState(() => _subWordHighlight = v),
        ),
        const SizedBox(height: 6),
        FilledButton.tonalIcon(
          onPressed: () => ref
              .read(vexumiAiProvider.notifier)
              .applySubtitlesToCurrentProject(
                language: _subLanguage,
                wordHighlight: _subWordHighlight,
                stylePreset: _subStylePreset,
                animationOverride: _subAnimation,
              ),
          icon: const Icon(FluentIcons.closed_caption_20_regular, size: 17),
          label: Text(
            isRu
                ? 'Создать субтитры на таймлайне'
                : 'Generate Timeline Subtitles',
          ),
        ),

        const SizedBox(height: 16),
        const Divider(height: 1),
        const SizedBox(height: 12),

        // Licensed Music & Auto Ducking Section
        Text(
          isRu
              ? 'Лицензионная фоновая музыка (CC0 / Royalty-Free)'
              : 'Licensed Background Music (CC0 / Royalty-Free)',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          isRu
              ? 'Встроенный синтезатор Vexumi генерирует треки с открытой лицензией CC0 1.0 и автоматически приглушает громкость во время речи.'
              : 'Vexumi built-in synthesizer generates CC0 1.0 Public Domain tracks and automatically ducks volume during speech.',
          style: TextStyle(fontSize: 11, color: c.textSecondary),
        ),
        const SizedBox(height: 8),
        ...VexumiAiNotifier.builtInLicensedMusic.map(
          (track) => Card(
            margin: const EdgeInsets.only(bottom: 6),
            color: c.surfaceElevated,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
              side: BorderSide(color: c.borderSubtle),
            ),
            child: ListTile(
              dense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
              leading: Icon(FluentIcons.music_note_2_20_regular,
                  size: 18, color: c.primary),
              title: Text(
                isRu ? track.titleRu : track.titleEn,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              subtitle: Text(
                '${track.bpm} BPM • ${track.licenseName}',
                style: TextStyle(fontSize: 10.5, color: c.textSecondary),
              ),
              trailing: IconButton(
                tooltip: isRu
                    ? 'Добавить с авто-приглушением'
                    : 'Add with speech ducking',
                icon: Icon(FluentIcons.add_circle_20_regular,
                    size: 19, color: c.primary),
                onPressed: () => ref
                    .read(vexumiAiProvider.notifier)
                    .addLicensedBackgroundMusic(track),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
