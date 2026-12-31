import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/ai_models.dart';
import '../../ai/vexumi_ai_service.dart';
import '../widgets/common/compact_switch_tile.dart';
import '../../core/l10n/app_localizations.dart';
import '../../core/theme/vexumi_theme.dart';
import '../../integrations/platform_integrations_service.dart';
import '../widgets/instagram_account_controls.dart';
import '../../state/settings_provider.dart';

class SettingsDialog extends ConsumerWidget {
  const SettingsDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = VexumiColors.of(context);
    final s = AppStrings(ref.watch(settingsProvider.select((v) => v.language)));

    return RepaintBoundary(
      child: Dialog(
        elevation: 0,
        backgroundColor: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 740, maxHeight: 680),
          child: Stack(
            children: [
              const Positioned.fill(
                child: RepaintBoundary(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.all(
                        Radius.circular(VexumiSpacing.radiusLg),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Color(0x52000000),
                          blurRadius: 24,
                          offset: Offset(0, 10),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Material(
                color: c.surface,
                animationDuration: Duration.zero,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
                  side: BorderSide(color: c.border),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    Container(
                      height: 54,
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      decoration: BoxDecoration(
                        border:
                            Border(bottom: BorderSide(color: c.borderSubtle)),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            FluentIcons.settings_20_regular,
                            color: c.primary,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              s.appSettings,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: s.close,
                            icon: const Icon(
                              FluentIcons.dismiss_20_regular,
                              size: 18,
                            ),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ],
                      ),
                    ),
                    const Expanded(
                      child: SettingsView(isEmbeddedInDialog: true),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SettingsView extends StatefulWidget {
  const SettingsView({super.key, this.isEmbeddedInDialog = false});

  final bool isEmbeddedInDialog;

  static const List<Widget> _sections = <Widget>[
    _AppearanceSettingsSection(),
    _TypographySettingsSection(),
    _LanguageSettingsSection(),
    _AutosaveSettingsSection(),
    _WorkspaceLayoutSettingsSection(),
    _AiToggleSettingsSection(),
    _PlatformIntegrationsSettingsSection(),
  ];

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  // On first open inside the modal dialog, mount the first visible section on
  // frame 1 and the remaining lazy sections on frame 2 so opening Settings
  // never causes a one-off long build frame.
  late bool _allSectionsReady;

  @override
  void initState() {
    super.initState();
    _allSectionsReady = !widget.isEmbeddedInDialog;
    if (!_allSectionsReady) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _allSectionsReady) return;
        setState(() => _allSectionsReady = true);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasHeader = !widget.isEmbeddedInDialog;
    final sectionCount =
        _allSectionsReady ? SettingsView._sections.length : 1;
    final totalItems = sectionCount + (hasHeader ? 1 : 0);

    final list = ListView.builder(
      scrollCacheExtent:
          ScrollCacheExtent.pixels(widget.isEmbeddedInDialog ? 0.0 : 250.0),
      padding: EdgeInsets.symmetric(
        horizontal: widget.isEmbeddedInDialog ? 24 : 32,
        vertical: widget.isEmbeddedInDialog ? 20 : 28,
      ),
      itemCount: totalItems,
      itemBuilder: (context, index) {
        if (hasHeader && index == 0) {
          return const _SettingsPageHeader();
        }
        final sectionIndex = hasHeader ? index - 1 : index;
        final child = SettingsView._sections[sectionIndex];
        if (sectionIndex == SettingsView._sections.length - 1) {
          return child;
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 18),
          child: child,
        );
      },
    );

    if (widget.isEmbeddedInDialog) {
      return list;
    }
    return _ThemedSettingsPageSurface(child: list);
  }
}

class _ThemedSettingsPageSurface extends StatelessWidget {
  const _ThemedSettingsPageSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: VexumiColors.of(context).background,
      animationDuration: Duration.zero,
      child: child,
    );
  }
}

class _SettingsPageHeader extends ConsumerWidget {
  const _SettingsPageHeader();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = AppStrings(ref.watch(settingsProvider.select((v) => v.language)));
    final c = VexumiColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Row(
        children: [
          Icon(
            FluentIcons.settings_24_regular,
            size: 24,
            color: c.primary,
          ),
          const SizedBox(width: 12),
          Text(
            s.appSettings,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _AppearanceSettingsSection extends ConsumerWidget {
  const _AppearanceSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appearance = ref.watch(settingsProvider.select(
      (v) => (language: v.language, themeMode: v.themeMode),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(appearance.language);

    final themeSpecs =
        <(AppThemeMode, String, String, IconData, VexumiPalette)>[
      (
        AppThemeMode.dark,
        s.themeDarkName,
        s.themeDarkDesc,
        FluentIcons.weather_moon_20_regular,
        VexumiPalette.dark,
      ),
      (
        AppThemeMode.light,
        s.themeLightName,
        s.themeLightDesc,
        FluentIcons.weather_sunny_20_regular,
        VexumiPalette.light,
      ),
      (
        AppThemeMode.oled,
        s.themeOledName,
        s.themeOledDesc,
        FluentIcons.color_20_regular,
        VexumiPalette.oled,
      ),
      (
        AppThemeMode.midnightBlue,
        s.themeMidnightBlueName,
        s.themeMidnightBlueDesc,
        FluentIcons.weather_moon_20_filled,
        VexumiPalette.midnightBlue,
      ),
      (
        AppThemeMode.graphite,
        s.themeGraphiteName,
        s.themeGraphiteDesc,
        FluentIcons.dark_theme_20_regular,
        VexumiPalette.graphite,
      ),
      (
        AppThemeMode.nord,
        s.themeNordName,
        s.themeNordDesc,
        FluentIcons.weather_snowflake_20_regular,
        VexumiPalette.nord,
      ),
      (
        AppThemeMode.violet,
        s.themeVioletName,
        s.themeVioletDesc,
        FluentIcons.sparkle_20_regular,
        VexumiPalette.violet,
      ),
      (
        AppThemeMode.emerald,
        s.themeEmeraldName,
        s.themeEmeraldDesc,
        FluentIcons.leaf_two_20_regular,
        VexumiPalette.emerald,
      ),
    ];

    return _SettingsSectionCard(
      icon: FluentIcons.color_20_regular,
      title: s.appearanceTitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Builder(
            builder: (ctx) => Text(
              s.themeTitle,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: VexumiColors.of(ctx).textSecondary,
              ),
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (ctx, constraints) {
              final cols = constraints.maxWidth >= 680
                  ? 4
                  : (constraints.maxWidth >= 460 ? 2 : 1);
              const gap = 10.0;
              final cardWidth =
                  (constraints.maxWidth - gap * (cols - 1)) / cols;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final spec in themeSpecs)
                    SizedBox(
                      width: cardWidth,
                      child: _ThemeOptionCard(
                        mode: spec.$1,
                        selected: appearance.themeMode == spec.$1,
                        title: spec.$2,
                        subtitle: spec.$3,
                        icon: spec.$4,
                        previewBg: spec.$5.background,
                        previewSurface: spec.$5.surfaceElevated,
                        previewAccent: spec.$5.primary,
                        previewText: spec.$5.textPrimary,
                        onTap: () => notifier.setThemeMode(spec.$1),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _TypographySettingsSection extends ConsumerWidget {
  const _TypographySettingsSection();

  static const _sample =
      'Аа Бб Вв — Быстрый видеомонтаж в Vexumi Studio • 00:01:24:15';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final typo = ref.watch(settingsProvider.select(
      (v) => (language: v.language, fontFamily: v.fontFamily),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(typo.language);

    return _SettingsSectionCard(
      icon: FluentIcons.text_font_20_regular,
      title: s.typographyTitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Builder(
            builder: (ctx) => Text(
              s.fontFamilySetting,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: VexumiColors.of(ctx).textSecondary,
              ),
            ),
          ),
          const SizedBox(height: 12),
          _FontOptionTile(
            font: AppFontFamily.system,
            selected: typo.fontFamily == AppFontFamily.system,
            title: s.fontSystemName,
            description: s.fontSystemDesc,
            sampleText: _sample,
            onTap: () => notifier.setFontFamily(AppFontFamily.system),
          ),
          const SizedBox(height: 8),
          _FontOptionTile(
            font: AppFontFamily.googleSans,
            selected: typo.fontFamily == AppFontFamily.googleSans,
            title: s.fontGoogleSansName,
            description: s.fontGoogleSansDesc,
            sampleText: _sample,
            onTap: () => notifier.setFontFamily(AppFontFamily.googleSans),
          ),
          const SizedBox(height: 8),
          _FontOptionTile(
            font: AppFontFamily.jetbrainsMono,
            selected: typo.fontFamily == AppFontFamily.jetbrainsMono,
            title: s.fontJetBrainsMonoName,
            description: s.fontJetBrainsMonoDesc,
            sampleText: _sample,
            onTap: () => notifier.setFontFamily(AppFontFamily.jetbrainsMono),
          ),
        ],
      ),
    );
  }
}

class _LanguageSettingsSection extends ConsumerWidget {
  const _LanguageSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final language = ref.watch(settingsProvider.select((v) => v.language));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(language);
    final c = VexumiColors.of(context);

    return _SettingsSectionCard(
      icon: FluentIcons.local_language_20_regular,
      title: s.languageSetting,
      child: Row(
        children: [
          Expanded(
            child: Text(
              s.languageSetting,
              style: TextStyle(fontSize: 13, color: c.textPrimary),
            ),
          ),
          SegmentedButton<AppLanguage>(
            segments: const [
              ButtonSegment(
                value: AppLanguage.en,
                label: Text('English'),
              ),
              ButtonSegment(
                value: AppLanguage.ru,
                label: Text('Русский'),
              ),
            ],
            selected: {language},
            onSelectionChanged: (sel) => notifier.setLanguage(sel.first),
          ),
        ],
      ),
    );
  }
}

class _AutosaveSettingsSection extends ConsumerWidget {
  const _AutosaveSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auto = ref.watch(settingsProvider.select(
      (v) => (
        language: v.language,
        autosaveEnabled: v.autosaveEnabled,
        autosaveSeconds: v.autosaveSeconds,
        autosaveBackups: v.autosaveBackups,
      ),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(auto.language);

    return _SettingsSectionCard(
      icon: FluentIcons.save_20_regular,
      title: s.autosave,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            title: Text(s.autosave),
            value: auto.autosaveEnabled,
            onChanged: notifier.setAutosaveEnabled,
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            initialValue: auto.autosaveSeconds,
            decoration: InputDecoration(labelText: s.autosaveInterval),
            items: SettingsState.autosaveIntervals.map((seconds) {
              final unit = seconds < 60
                  ? (s.isRu ? 'с' : 's')
                  : (s.isRu ? 'мин' : 'min');
              return DropdownMenuItem(
                value: seconds,
                child: Text(
                  seconds == SettingsState.autosaveImmediately
                      ? (s.isRu ? 'Сразу' : 'Immediately')
                      : '${seconds < 60 ? seconds : seconds ~/ 60} $unit',
                ),
              );
            }).toList(),
            onChanged: auto.autosaveEnabled
                ? (value) => notifier.setAutosaveSeconds(value!)
                : null,
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            initialValue: auto.autosaveBackups,
            decoration: InputDecoration(labelText: s.autosaveBackups),
            items: List.generate(
              11,
              (count) => DropdownMenuItem(value: count, child: Text('$count')),
            ),
            onChanged: (value) => notifier.setAutosaveBackups(value!),
          ),
        ],
      ),
    );
  }
}

class _WorkspaceLayoutSettingsSection extends ConsumerWidget {
  const _WorkspaceLayoutSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layout = ref.watch(settingsProvider.select(
      (v) => (
        language: v.language,
        leftPanelWidth: v.leftPanelWidth,
        rightPanelWidth: v.rightPanelWidth,
        timelineHeight: v.timelineHeight,
      ),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(layout.language);
    final c = VexumiColors.of(context);

    return _SettingsSectionCard(
      icon: FluentIcons.options_20_regular,
      title: s.workspaceLayoutTitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              _DimensionChip(
                label: s.leftPanelLabel,
                value: '${layout.leftPanelWidth.round()} px',
              ),
              _DimensionChip(
                label: s.rightPanelLabel,
                value: '${layout.rightPanelWidth.round()} px',
              ),
              _DimensionChip(
                label: s.timelinePanelLabel,
                value: '${layout.timelineHeight.round()} px',
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  s.resetLayoutDesc,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: notifier.resetPanelSizes,
                icon: const Icon(
                  FluentIcons.arrow_reset_20_regular,
                  size: 17,
                ),
                label: Text(s.resetLayoutButton),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AiToggleSettingsSection extends ConsumerWidget {
  const _AiToggleSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ai = ref.watch(settingsProvider.select(
      (v) => (language: v.language, aiDisabled: v.aiDisabled),
    ));
    final notifier = ref.read(settingsProvider.notifier);
    final s = AppStrings(ai.language);
    final c = VexumiColors.of(context);

    return _SettingsSectionCard(
      icon: FluentIcons.sparkle_20_regular,
      title: ai.aiDisabled
          ? (s.isRu ? 'Искусственный интеллект' : 'Artificial Intelligence')
          : (s.isRu
              ? 'Искусственный интеллект (Vexumi AI)'
              : 'Artificial Intelligence (Vexumi AI)'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CompactSwitchTile(
            key: const ValueKey('settings-disable-ai'),
            title: s.isRu ? 'Отключить ИИ' : 'Disable AI',
            value: ai.aiDisabled,
            onChanged: notifier.setAiDisabled,
          ),
          const SizedBox(height: 8),
          Text(
            s.isRu
                ? 'Убирает все функции ИИ из интерфейса и не даёт им работать. Проекты, субтитры и результаты анализа сохраняются.'
                : 'Removes every AI feature from the interface and stops it from running. Projects, subtitles and analysis results are kept.',
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
          if (!ai.aiDisabled) ...[
            const SizedBox(height: 16),
            const _AiSettingsSection(),
          ],
        ],
      ),
    );
  }
}

class _PlatformIntegrationsSettingsSection extends ConsumerWidget {
  const _PlatformIntegrationsSettingsSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = AppStrings(ref.watch(settingsProvider.select((v) => v.language)));
    return _SettingsSectionCard(
      icon: FluentIcons.plug_connected_20_regular,
      title: s.isRu ? 'Интеграции с платформами' : 'Platform Integrations',
      child: const _PlatformIntegrationsSection(),
    );
  }
}

class _SettingsSectionCard extends StatelessWidget {
  const _SettingsSectionCard({
    required this.icon,
    required this.title,
    required this.child,
  });

  final IconData icon;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: c.surface,
      animationDuration: Duration.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, size: 19, color: c.primary),
                const SizedBox(width: 10),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            child,
          ],
        ),
      ),
    );
  }
}

class _ThemeOptionCard extends StatelessWidget {
  const _ThemeOptionCard({
    required this.mode,
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.previewBg,
    required this.previewSurface,
    required this.previewAccent,
    required this.previewText,
    required this.onTap,
  });

  final AppThemeMode mode;
  final bool selected;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color previewBg;
  final Color previewSurface;
  final Color previewAccent;
  final Color previewText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: selected ? c.primaryMuted : c.surfaceElevated,
      animationDuration: Duration.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
        side: BorderSide(
          color: selected ? c.primary : c.border,
          width: selected ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
        hoverColor: selected ? c.selectedMutedHoverOverlay : c.hoverOverlay,
        highlightColor: selected
            ? c.selectedMutedPressedOverlay
            : c.pressedOverlay,
        splashColor: c.selectedMutedPressedOverlay,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _ThemePreviewSwatch(
                previewBg: previewBg,
                previewSurface: previewSurface,
                previewAccent: previewAccent,
                previewText: previewText,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Icon(
                    icon,
                    size: 17,
                    color: selected ? c.primary : c.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  if (selected)
                    Icon(
                      FluentIcons.checkmark_circle_20_filled,
                      size: 18,
                      color: c.primary,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11.5, color: c.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThemePreviewSwatch extends StatelessWidget {
  const _ThemePreviewSwatch({
    required this.previewBg,
    required this.previewSurface,
    required this.previewAccent,
    required this.previewText,
  });

  final Color previewBg;
  final Color previewSurface;
  final Color previewAccent;
  final Color previewText;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Container(
        height: 46,
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          color: previewBg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: previewText.withValues(alpha: 0.16),
            width: 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 24,
              decoration: BoxDecoration(
                color: previewSurface,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    height: 6,
                    width: 48,
                    decoration: BoxDecoration(
                      color: previewAccent,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Container(
                    height: 5,
                    width: 68,
                    decoration: BoxDecoration(
                      color: previewText.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(3),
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

class _FontOptionTile extends StatelessWidget {
  const _FontOptionTile({
    required this.font,
    required this.selected,
    required this.title,
    required this.description,
    required this.sampleText,
    required this.onTap,
  });

  final AppFontFamily font;
  final bool selected;
  final String title;
  final String description;
  final String sampleText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: selected ? c.primaryMuted : c.surfaceElevated,
      animationDuration: Duration.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        side: BorderSide(
          color: selected ? c.primary : c.border,
          width: selected ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        hoverColor: selected ? c.selectedMutedHoverOverlay : c.hoverOverlay,
        highlightColor: selected
            ? c.selectedMutedPressedOverlay
            : c.pressedOverlay,
        splashColor: c.selectedMutedPressedOverlay,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(
                FluentIcons.text_font_20_regular,
                size: 19,
                color: selected ? c.primary : c.textSecondary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontFamily: font.fontFamilyName,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      sampleText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: font.fontFamilyName,
                        fontSize: 12.5,
                        color: c.textPrimary.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                selected
                    ? FluentIcons.checkmark_circle_20_filled
                    : FluentIcons.circle_20_regular,
                size: 19,
                color: selected ? c.primary : c.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DimensionChip extends StatelessWidget {
  const _DimensionChip({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: c.surfaceElevated,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$label: ',
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _AiSettingsSection extends ConsumerStatefulWidget {
  const _AiSettingsSection();

  @override
  ConsumerState<_AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends ConsumerState<_AiSettingsSection> {
  final TextEditingController _apiKeyCtrl = TextEditingController();
  final TextEditingController _endpointCtrl = TextEditingController();
  final TextEditingController _llmModelCtrl = TextEditingController();
  final TextEditingController _sttModelCtrl = TextEditingController();
  final TextEditingController _whisperBinCtrl = TextEditingController();
  final TextEditingController _whisperModelCtrl = TextEditingController();
  bool _hasSavedKey = false;

  @override
  void initState() {
    super.initState();
    final aiState = ref.read(vexumiAiProvider);
    _endpointCtrl.text = aiState.customEndpoint;
    _llmModelCtrl.text = aiState.selectedLlmModel;
    _sttModelCtrl.text = aiState.selectedSttModel;
    _whisperBinCtrl.text = aiState.whisperBinaryPath;
    _whisperModelCtrl.text = aiState.whisperModelPath;
    _refreshKeyStatus(aiState.providerKind);
  }

  Future<void> _refreshKeyStatus(AiProviderKind kind) async {
    final hasKey = await ref.read(vexumiAiProvider.notifier).hasApiKey(kind);
    if (mounted) {
      setState(() => _hasSavedKey = hasKey);
    }
  }

  @override
  void dispose() {
    _apiKeyCtrl.dispose();
    _endpointCtrl.dispose();
    _llmModelCtrl.dispose();
    _sttModelCtrl.dispose();
    _whisperBinCtrl.dispose();
    _whisperModelCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final aiState = ref.watch(vexumiAiProvider);
    final isRu =
        ref.watch(settingsProvider.select((v) => v.language)) == AppLanguage.ru;
    final c = VexumiColors.of(context);
    final notifier = ref.read(vexumiAiProvider.notifier);
    final health = aiState.providerHealth;

    final Color statusColor = switch (health.state) {
      AiProviderHealthState.ready => c.success,
      AiProviderHealthState.checking => c.primary,
      AiProviderHealthState.error ||
      AiProviderHealthState.budgetExceeded => c.danger,
      AiProviderHealthState.consentRequired => c.warning,
      AiProviderHealthState.unconfigured => c.textSecondary,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          isRu
              ? 'Vexumi AI может работать полностью локально на вашем ПК или подключаться к внешним провайдерам (OpenAI-compatible, Google Gemini, локальный сервер Ollama). API-ключи защищены через Windows DPAPI (CryptProtectData) и никогда не попадают в логи или файлы проекта.'
              : 'Vexumi AI runs locally on your PC or connects to external providers (OpenAI-compatible, Google Gemini, local Ollama). API keys are encrypted via Windows DPAPI (CryptProtectData) and never appear in logs or project files.',
          style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<AiProviderKind>(
          initialValue: aiState.providerKind,
          decoration: InputDecoration(
            labelText: isRu ? 'Провайдер ИИ' : 'AI Provider',
          ),
          items: [
            DropdownMenuItem(
              value: AiProviderKind.localEngine,
              child: Text(
                isRu
                    ? 'Локальный движок Vexumi DSP + whisper.cpp (Офлайн)'
                    : 'Vexumi Local DSP Engine + whisper.cpp (Offline)',
              ),
            ),
            const DropdownMenuItem(
              value: AiProviderKind.ollamaLocal,
              child: Text('Ollama Local Server (http://127.0.0.1:11434)'),
            ),
            const DropdownMenuItem(
              value: AiProviderKind.openAiCompatible,
              child: Text('OpenAI / Compatible API (LLM + Whisper STT)'),
            ),
            const DropdownMenuItem(
              value: AiProviderKind.gemini,
              child: Text('Google Gemini API'),
            ),
          ],
          onChanged: (val) {
            if (val != null) {
              notifier.setProviderKind(val);
              _refreshKeyStatus(val);
            }
          },
        ),
        const SizedBox(height: 10),

        // Provider Status & Check Connection Row
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: c.surfaceElevated,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: statusColor.withValues(alpha: 0.55)),
          ),
          child: Row(
            children: [
              Icon(
                health.isReady
                    ? FluentIcons.checkmark_circle_20_filled
                    : FluentIcons.info_20_regular,
                size: 18,
                color: statusColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isRu ? health.messageRu : health.messageEn,
                  style: TextStyle(fontSize: 12, color: c.textPrimary),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: health.state == AiProviderHealthState.checking
                    ? null
                    : () {
                        notifier.setCustomEndpoint(_endpointCtrl.text);
                        notifier.setWhisperPaths(
                          binaryPath: _whisperBinCtrl.text,
                          modelPath: _whisperModelCtrl.text,
                        );
                        notifier.checkProviderConnection();
                      },
                icon: const Icon(
                  FluentIcons.plug_connected_20_regular,
                  size: 15,
                ),
                label: Text(
                  isRu ? 'Проверить соединение' : 'Check Connection',
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ],
          ),
        ),

        if (aiState.providerKind == AiProviderKind.localEngine) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _whisperBinCtrl,
                  decoration: InputDecoration(
                    labelText: isRu
                        ? 'Путь к whisper-cli.exe (опционально)'
                        : 'Path to whisper-cli.exe (optional)',
                  ),
                  onSubmitted: (v) => notifier.setWhisperPaths(binaryPath: v),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _whisperModelCtrl,
                  decoration: InputDecoration(
                    labelText: isRu
                        ? 'Путь к модели ggml-*.bin (опционально)'
                        : 'Path to ggml-*.bin model (optional)',
                  ),
                  onSubmitted: (v) => notifier.setWhisperPaths(modelPath: v),
                ),
              ),
            ],
          ),
        ],

        if (aiState.providerKind != AiProviderKind.localEngine) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _endpointCtrl,
            decoration: InputDecoration(
              labelText: isRu ? 'URL API / Сервера' : 'Endpoint URL',
            ),
            onSubmitted: (v) => notifier.setCustomEndpoint(v),
          ),
          const SizedBox(height: 12),
          if (aiState.providerKind != AiProviderKind.ollamaLocal) ...[
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _apiKeyCtrl,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: isRu
                          ? 'API-ключ (${_hasSavedKey ? "защищён в Windows DPAPI" : "не задан"})'
                          : 'API Key (${_hasSavedKey ? "protected in Windows DPAPI" : "not set"})',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.tonalIcon(
                  onPressed: () async {
                    notifier.setCustomEndpoint(_endpointCtrl.text);
                    await notifier.saveApiKey(
                      aiState.providerKind,
                      _apiKeyCtrl.text.trim(),
                    );
                    _apiKeyCtrl.clear();
                    await _refreshKeyStatus(aiState.providerKind);
                  },
                  icon: const Icon(
                    FluentIcons.shield_keyhole_20_regular,
                    size: 16,
                  ),
                  label: Text(isRu ? 'Сохранить ключ' : 'Save Key'),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],

          // Model selection from discovered models or manual entry
          Row(
            children: [
              if (health.availableModels.isNotEmpty) ...[
                Expanded(
                  child: DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue:
                        health.availableModels.contains(
                          aiState.selectedLlmModel,
                        )
                        ? aiState.selectedLlmModel
                        : health.availableModels.first,
                    decoration: InputDecoration(
                      labelText: isRu
                          ? 'Доступные модели провайдера'
                          : 'Available Provider Models',
                    ),
                    items: health.availableModels
                        .map((m) => DropdownMenuItem(value: m, child: Text(m)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) {
                        _llmModelCtrl.text = v;
                        notifier.setSelectedLlmModel(v);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: TextField(
                  controller: _llmModelCtrl,
                  decoration: InputDecoration(
                    labelText: isRu ? 'ID модели LLM' : 'LLM Model ID',
                  ),
                  onChanged: notifier.setSelectedLlmModel,
                ),
              ),
              if (aiState.providerKind == AiProviderKind.openAiCompatible) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _sttModelCtrl,
                    decoration: InputDecoration(
                      labelText: isRu
                          ? 'ID модели STT (например, whisper-1)'
                          : 'STT Model ID (e.g. whisper-1)',
                    ),
                    onChanged: notifier.setSelectedSttModel,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),

          // Monthly budget & estimated spend controls
          Row(
            children: [
              Expanded(
                child: Text(
                  isRu
                      ? 'Лимит расходов: \$${aiState.maxMonthlyBudgetUsd.toStringAsFixed(0)}/мес • Израсходовано: \$${aiState.estimatedSpendUsd.toStringAsFixed(4)}'
                      : 'Monthly budget limit: \$${aiState.maxMonthlyBudgetUsd.toStringAsFixed(0)} • Estimated spend: \$${aiState.estimatedSpendUsd.toStringAsFixed(4)}',
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ),
              SizedBox(
                width: 160,
                child: Slider(
                  value: aiState.maxMonthlyBudgetUsd.clamp(1.0, 100.0),
                  min: 1.0,
                  max: 100.0,
                  divisions: 99,
                  onChanged: notifier.setMaxMonthlyBudget,
                ),
              ),
              TextButton(
                onPressed: notifier.resetEstimatedSpend,
                child: Text(
                  isRu ? 'Сбросить счётчик' : 'Reset Spend',
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),

          Material(
            color: aiState.cloudConsentGranted
                ? c.primaryMuted
                : c.surfaceElevated,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(
                color: aiState.cloudConsentGranted
                    ? c.primary.withValues(alpha: 0.45)
                    : c.borderSubtle,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: SwitchListTile(
              dense: true,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 2,
              ),
              hoverColor: aiState.cloudConsentGranted
                  ? c.selectedMutedHoverOverlay
                  : c.hoverOverlay,
              title: Text(
                isRu
                    ? 'Разрешить отправку метаданных и аудио в выбранный облачный API'
                    : 'Allow sending metadata & audio to the selected cloud API',
                style: TextStyle(fontSize: 12.5, color: c.textPrimary),
              ),
              value: aiState.cloudConsentGranted,
              onChanged: (v) => notifier.setCloudConsent(v),
            ),
          ),
        ],
      ],
    );
  }
}

class _PlatformIntegrationsSection extends ConsumerStatefulWidget {
  const _PlatformIntegrationsSection();

  @override
  ConsumerState<_PlatformIntegrationsSection> createState() =>
      _PlatformIntegrationsSectionState();
}

class _PlatformIntegrationsSectionState
    extends ConsumerState<_PlatformIntegrationsSection> {
  final TextEditingController _twitchClientIdCtrl = TextEditingController();
  final TextEditingController _twitchTokenCtrl = TextEditingController();

  final TextEditingController _ytClientIdCtrl = TextEditingController();
  final TextEditingController _ytTokenCtrl = TextEditingController();

  final TextEditingController _ttKeyCtrl = TextEditingController();
  final TextEditingController _ttTokenCtrl = TextEditingController();

  @override
  void dispose() {
    _twitchClientIdCtrl.dispose();
    _twitchTokenCtrl.dispose();
    _ytClientIdCtrl.dispose();
    _ytTokenCtrl.dispose();
    _ttKeyCtrl.dispose();
    _ttTokenCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final integrations = ref.watch(platformIntegrationsProvider);
    final notifier = ref.read(platformIntegrationsProvider.notifier);
    final isRu =
        ref.watch(settingsProvider.select((v) => v.language)) == AppLanguage.ru;
    final c = VexumiColors.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          isRu
              ? 'Подключение аккаунтов выполняется строго через официальные протоколы OAuth 2.0. Vexumi Studio никогда не запрашивает пароли от ваших аккаунтов.'
              : 'Account connections strictly use official OAuth 2.0 flows. Vexumi Studio never asks for your account passwords.',
          style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4),
        ),
        const SizedBox(height: 14),

        // Twitch OAuth Card
        _PlatformOAuthBox(
          title: 'Twitch (Helix API • OAuth 2.0)',
          status: integrations.twitch,
          clientIdCtrl: _twitchClientIdCtrl,
          tokenCtrl: _twitchTokenCtrl,
          clientIdLabel: 'Twitch Client ID',
          tokenLabel: isRu
              ? 'OAuth Access Token (или оставьте пустым для входа через браузер)'
              : 'OAuth Access Token (or leave empty for browser OAuth)',
          isRu: isRu,
          onConnect: (launchBrowser) {
            notifier.connectTwitchOAuth(
              clientId: _twitchClientIdCtrl.text,
              oauthAccessToken: _twitchTokenCtrl.text,
              launchBrowserFlow: launchBrowser,
              isRu: isRu,
            );
            _twitchTokenCtrl.clear();
          },
          onDisconnect: () =>
              notifier.disconnectPlatform(ContentPlatform.twitch),
        ),
        const SizedBox(height: 12),

        // YouTube OAuth Card
        _PlatformOAuthBox(
          title: 'YouTube & YouTube Shorts (Data API v3 • OAuth 2.0)',
          status: integrations.youtube,
          clientIdCtrl: _ytClientIdCtrl,
          tokenCtrl: _ytTokenCtrl,
          clientIdLabel: 'Google OAuth Client ID',
          tokenLabel: isRu
              ? 'OAuth Access Token (или вход через браузер)'
              : 'OAuth Access Token (or browser OAuth)',
          isRu: isRu,
          onConnect: (launchBrowser) {
            notifier.connectYouTubeOAuth(
              clientId: _ytClientIdCtrl.text,
              oauthAccessToken: _ytTokenCtrl.text,
              launchBrowserFlow: launchBrowser,
              isRu: isRu,
            );
            _ytTokenCtrl.clear();
          },
          onDisconnect: () =>
              notifier.disconnectPlatform(ContentPlatform.youtube),
        ),
        const SizedBox(height: 12),

        // TikTok OAuth Card
        _PlatformOAuthBox(
          title: 'TikTok (Login Kit & Content Posting API v2)',
          status: integrations.tiktok,
          clientIdCtrl: _ttKeyCtrl,
          tokenCtrl: _ttTokenCtrl,
          clientIdLabel: 'TikTok Client Key',
          tokenLabel: isRu
              ? 'OAuth Access Token (или вход через браузер)'
              : 'OAuth Access Token (or browser OAuth)',
          isRu: isRu,
          onConnect: (launchBrowser) {
            notifier.connectTikTokOAuth(
              clientKey: _ttKeyCtrl.text,
              oauthAccessToken: _ttTokenCtrl.text,
              launchBrowserFlow: launchBrowser,
              isRu: isRu,
            );
            _ttTokenCtrl.clear();
          },
          onDisconnect: () =>
              notifier.disconnectPlatform(ContentPlatform.tiktok),
        ),
        const SizedBox(height: 12),
        Text('Instagram Reels', style: Theme.of(context).textTheme.titleSmall),
        InstagramAccountControls(
          isRu: isRu,
          enabled: !integrations.isPublishing,
        ),
      ],
    );
  }
}

class _PlatformOAuthBox extends StatelessWidget {
  const _PlatformOAuthBox({
    required this.title,
    required this.status,
    required this.clientIdCtrl,
    required this.tokenCtrl,
    required this.clientIdLabel,
    required this.tokenLabel,
    required this.isRu,
    required this.onConnect,
    required this.onDisconnect,
  });

  final String title;
  final PlatformAccountStatus status;
  final TextEditingController clientIdCtrl;
  final TextEditingController tokenCtrl;
  final String clientIdLabel;
  final String tokenLabel;
  final bool isRu;
  final ValueChanged<bool> onConnect;
  final VoidCallback onDisconnect;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: c.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: status.connected ? c.primary : c.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  status.connected
                      ? FluentIcons.checkmark_circle_20_filled
                      : FluentIcons.plug_disconnected_20_regular,
                  size: 18,
                  color: status.connected ? c.success : c.textSecondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: status.connected
                        ? c.success.withValues(alpha: 0.14)
                        : c.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: status.connected ? c.success : c.borderSubtle,
                    ),
                  ),
                  child: Text(
                    status.connected
                        ? (isRu ? 'Проверено' : 'Verified')
                        : (isRu ? 'Не проверено' : 'Unverified'),
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: status.connected ? c.success : c.textSecondary,
                    ),
                  ),
                ),
                if (status.connected)
                  TextButton.icon(
                    onPressed: onDisconnect,
                    icon: Icon(
                      FluentIcons.plug_disconnected_16_regular,
                      size: 14,
                      color: c.danger,
                    ),
                    label: Text(
                      isRu ? 'Отключить' : 'Disconnect',
                      style: TextStyle(fontSize: 11.5, color: c.danger),
                    ),
                  ),
              ],
            ),
            if (status.connected && status.username != null) ...[
              const SizedBox(height: 4),
              Text(
                isRu
                    ? 'Подключён аккаунт: ${status.username}'
                    : 'Connected account: ${status.username}',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.primary,
                ),
              ),
            ],
            if (status.statusMessage != null) ...[
              const SizedBox(height: 4),
              Text(
                status.statusMessage!,
                style: TextStyle(fontSize: 11.5, color: c.textSecondary),
              ),
            ],
            if (!status.connected) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: clientIdCtrl,
                      decoration: InputDecoration(
                        labelText: clientIdLabel,
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: tokenCtrl,
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: tokenLabel,
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () => onConnect(true),
                    icon: const Icon(FluentIcons.globe_16_regular, size: 15),
                    label: Text(
                      isRu
                          ? 'Войти через браузер (OAuth)'
                          : 'Browser OAuth Sign-In',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => onConnect(false),
                    icon: const Icon(FluentIcons.key_16_regular, size: 15),
                    label: Text(
                      isRu ? 'Сохранить токен' : 'Save Token',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
