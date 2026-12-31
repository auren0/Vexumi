import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/l10n/app_localizations.dart';
import '../core/theme/vexumi_theme.dart';
import 'app_services_provider.dart';

enum PreviewQuality {
  full(1.0, 'Full'),
  half(0.5, '1/2'),
  quarter(0.25, '1/4');

  const PreviewQuality(this.scale, this.label);
  final double scale;
  final String label;
}

@immutable
class SettingsState {
  /// "Immediately": a save follows every finished edit.
  static const int autosaveImmediately = 0;
  static const autosaveIntervals = [
    autosaveImmediately,
    15,
    30,
    60,
    120,
    300,
    600,
  ];
  static const double defaultLeftPanelWidth = 290.0;
  static const double defaultRightPanelWidth = 300.0;
  static const double defaultTimelineHeight = 290.0;

  const SettingsState({
    this.language = AppLanguage.en,
    this.themeMode = AppThemeMode.dark,
    this.fontFamily = AppFontFamily.googleSans,
    this.previewQuality = PreviewQuality.half,
    this.snapEnabled = true,
    this.followPlayhead = true,
    this.showProfiler = false,
    this.useProxyPlayback = false,
    this.showAiPanel = false,
    this.aiDisabled = true,
    this.autosaveEnabled = true,
    this.autosaveSeconds = 30,
    this.autosaveBackups = 3,
    this.monitorVolume = 1,
    this.monitorMuted = false,
    this.leftPanelWidth = defaultLeftPanelWidth,
    this.rightPanelWidth = defaultRightPanelWidth,
    this.timelineHeight = defaultTimelineHeight,
  });

  final AppLanguage language;
  final AppThemeMode themeMode;
  final AppFontFamily fontFamily;
  final PreviewQuality previewQuality;
  final bool snapEnabled;
  final bool followPlayhead;
  final bool showProfiler;
  final bool useProxyPlayback;
  final bool showAiPanel;

  /// Hides every AI feature and stops it from doing any work. Nothing the
  /// user made with AI is deleted.
  final bool aiDisabled;
  final bool autosaveEnabled;
  final int autosaveSeconds;
  final int autosaveBackups;
  final double monitorVolume;
  final bool monitorMuted;
  final double leftPanelWidth;
  final double rightPanelWidth;
  final double timelineHeight;

  SettingsState copyWith({
    AppLanguage? language,
    AppThemeMode? themeMode,
    AppFontFamily? fontFamily,
    PreviewQuality? previewQuality,
    bool? snapEnabled,
    bool? followPlayhead,
    bool? showProfiler,
    bool? useProxyPlayback,
    bool? showAiPanel,
    bool? aiDisabled,
    bool? autosaveEnabled,
    int? autosaveSeconds,
    int? autosaveBackups,
    double? monitorVolume,
    bool? monitorMuted,
    double? leftPanelWidth,
    double? rightPanelWidth,
    double? timelineHeight,
  }) {
    return SettingsState(
      language: language ?? this.language,
      themeMode: themeMode ?? this.themeMode,
      fontFamily: fontFamily ?? this.fontFamily,
      previewQuality: previewQuality ?? this.previewQuality,
      snapEnabled: snapEnabled ?? this.snapEnabled,
      followPlayhead: followPlayhead ?? this.followPlayhead,
      showProfiler: showProfiler ?? this.showProfiler,
      useProxyPlayback: useProxyPlayback ?? this.useProxyPlayback,
      showAiPanel: showAiPanel ?? this.showAiPanel,
      aiDisabled: aiDisabled ?? this.aiDisabled,
      autosaveEnabled: autosaveEnabled ?? this.autosaveEnabled,
      autosaveSeconds: autosaveSeconds ?? this.autosaveSeconds,
      autosaveBackups: autosaveBackups ?? this.autosaveBackups,
      monitorVolume: monitorVolume ?? this.monitorVolume,
      monitorMuted: monitorMuted ?? this.monitorMuted,
      leftPanelWidth: leftPanelWidth ?? this.leftPanelWidth,
      rightPanelWidth: rightPanelWidth ?? this.rightPanelWidth,
      timelineHeight: timelineHeight ?? this.timelineHeight,
    );
  }
}

class SettingsNotifier extends Notifier<SettingsState> {
  @override
  SettingsState build() {
    return _loadFromCache();
  }

  SettingsState _loadFromCache() {
    final cache = ref.read(sqliteCacheProvider);
    final savedLang = cache.getSetting('language');
    final lang = savedLang == 'ru' ? AppLanguage.ru : AppLanguage.en;

    final themeMode = AppThemeMode.fromStorage(cache.getSetting('theme_mode'));
    VexumiColors.setActiveMode(themeMode);

    final fontFamily = AppFontFamily.fromStorage(
      cache.getSetting('font_family'),
    );

    final leftW =
        double.tryParse(cache.getSetting('left_panel_width') ?? '') ??
        SettingsState.defaultLeftPanelWidth;
    final rightW =
        double.tryParse(cache.getSetting('right_panel_width') ?? '') ??
        SettingsState.defaultRightPanelWidth;
    final timelineH =
        double.tryParse(cache.getSetting('timeline_height') ?? '') ??
        SettingsState.defaultTimelineHeight;

    final savedSnap = cache.getSetting('snap_enabled');
    final snapEnabled = savedSnap == null ? true : savedSnap == 'true';

    final savedFollow = cache.getSetting('follow_playhead');
    final followPlayhead = savedFollow == null ? true : savedFollow == 'true';

    final interval = int.tryParse(cache.getSetting('autosave_seconds') ?? '');
    final monitor = double.tryParse(cache.getSetting('monitor_volume') ?? '');
    return SettingsState(
      // Off unless the user has chosen otherwise, old profiles included.
      aiDisabled: cache.getSetting('ai_disabled') != 'false',
      autosaveEnabled: cache.getSetting('autosave_enabled') != 'false',
      autosaveSeconds: SettingsState.autosaveIntervals.contains(interval)
          ? interval!
          : 30,
      autosaveBackups:
          (int.tryParse(cache.getSetting('autosave_backups') ?? '') ?? 3).clamp(
            0,
            10,
          ),
      monitorVolume: monitor != null && monitor.isFinite
          ? monitor.clamp(0.0, 1.0)
          : 1,
      monitorMuted: cache.getSetting('monitor_muted') == 'true',
      language: lang,
      themeMode: themeMode,
      fontFamily: fontFamily,
      snapEnabled: snapEnabled,
      followPlayhead: followPlayhead,
      leftPanelWidth: leftW.clamp(200.0, 520.0),
      rightPanelWidth: rightW.clamp(220.0, 520.0),
      timelineHeight: timelineH.clamp(160.0, 560.0),
    );
  }

  void reloadFromCache() {
    state = _loadFromCache();
  }

  void setAutosaveEnabled(bool enabled) {
    ref.read(sqliteCacheProvider).saveSetting('autosave_enabled', '$enabled');
    state = state.copyWith(autosaveEnabled: enabled);
  }

  void setAutosaveSeconds(int seconds) {
    if (!SettingsState.autosaveIntervals.contains(seconds)) return;
    ref.read(sqliteCacheProvider).saveSetting('autosave_seconds', '$seconds');
    state = state.copyWith(autosaveSeconds: seconds);
  }

  void setAutosaveBackups(int count) {
    final limit = count.clamp(0, 10);
    ref.read(sqliteCacheProvider).saveSetting('autosave_backups', '$limit');
    state = state.copyWith(autosaveBackups: limit);
  }

  void _syncMonitorGain() {
    ref
        .read(engineControllerProvider)
        .setAudioGain(
          state.monitorMuted ? 0 : state.monitorVolume,
          monitor: true,
        );
  }

  void previewMonitorVolume(double volume) {
    if (!volume.isFinite) return;
    ref
        .read(engineControllerProvider)
        .setAudioGain(
          state.monitorMuted ? 0 : volume.clamp(0.0, 1.0),
          monitor: true,
        );
  }

  void setMonitorVolume(double volume) {
    if (!volume.isFinite) return;
    final gain = volume.clamp(0.0, 1.0);
    ref.read(sqliteCacheProvider).saveSetting('monitor_volume', '$gain');
    state = state.copyWith(monitorVolume: gain);
    _syncMonitorGain();
  }

  void setMonitorMuted(bool muted) {
    ref.read(sqliteCacheProvider).saveSetting('monitor_muted', '$muted');
    state = state.copyWith(monitorMuted: muted);
    _syncMonitorGain();
  }

  void setLanguage(AppLanguage lang) {
    ref.read(sqliteCacheProvider).saveSetting('language', lang.name);
    state = state.copyWith(language: lang);
  }

  void setThemeMode(AppThemeMode mode) {
    VexumiColors.setActiveMode(mode);
    ref.read(sqliteCacheProvider).saveSetting('theme_mode', mode.storageKey);
    state = state.copyWith(themeMode: mode);
  }

  void setFontFamily(AppFontFamily font) {
    ref.read(sqliteCacheProvider).saveSetting('font_family', font.storageKey);
    state = state.copyWith(fontFamily: font);
  }

  void setPreviewQuality(PreviewQuality quality) {
    state = state.copyWith(previewQuality: quality);
  }

  void toggleSnap() {
    final next = !state.snapEnabled;
    ref
        .read(sqliteCacheProvider)
        .saveSetting('snap_enabled', next ? 'true' : 'false');
    state = state.copyWith(snapEnabled: next);
  }

  void toggleFollowPlayhead() {
    final next = !state.followPlayhead;
    ref
        .read(sqliteCacheProvider)
        .saveSetting('follow_playhead', next ? 'true' : 'false');
    state = state.copyWith(followPlayhead: next);
  }

  void toggleProfiler() {
    state = state.copyWith(showProfiler: !state.showProfiler);
  }

  void toggleProxyPlayback() {
    state = state.copyWith(useProxyPlayback: !state.useProxyPlayback);
  }

  void setAiDisabled(bool disabled) {
    ref.read(sqliteCacheProvider).saveSetting('ai_disabled', '$disabled');
    state = state.copyWith(aiDisabled: disabled);
  }

  void toggleAiPanel() {
    state = state.copyWith(showAiPanel: !state.showAiPanel);
  }

  void setShowAiPanel(bool show) {
    state = state.copyWith(showAiPanel: show);
  }

  void updatePanelSizes({
    double? leftPanelWidth,
    double? rightPanelWidth,
    double? timelineHeight,
    bool persist = true,
  }) {
    final nextLeft = (leftPanelWidth ?? state.leftPanelWidth).clamp(
      200.0,
      520.0,
    );
    final nextRight = (rightPanelWidth ?? state.rightPanelWidth).clamp(
      220.0,
      520.0,
    );
    final nextTimeline = (timelineHeight ?? state.timelineHeight).clamp(
      160.0,
      560.0,
    );

    state = state.copyWith(
      leftPanelWidth: nextLeft,
      rightPanelWidth: nextRight,
      timelineHeight: nextTimeline,
    );

    if (persist) {
      final cache = ref.read(sqliteCacheProvider);
      if (leftPanelWidth != null) {
        cache.saveSetting('left_panel_width', nextLeft.toStringAsFixed(1));
      }
      if (rightPanelWidth != null) {
        cache.saveSetting('right_panel_width', nextRight.toStringAsFixed(1));
      }
      if (timelineHeight != null) {
        cache.saveSetting('timeline_height', nextTimeline.toStringAsFixed(1));
      }
    }
  }

  void resetPanelSizes() {
    updatePanelSizes(
      leftPanelWidth: SettingsState.defaultLeftPanelWidth,
      rightPanelWidth: SettingsState.defaultRightPanelWidth,
      timelineHeight: SettingsState.defaultTimelineHeight,
      persist: true,
    );
  }
}

final settingsProvider = NotifierProvider<SettingsNotifier, SettingsState>(
  SettingsNotifier.new,
);
