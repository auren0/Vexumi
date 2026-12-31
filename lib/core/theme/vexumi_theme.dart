import 'package:flutter/material.dart';

enum AppThemeMode {
  dark('dark'),
  light('light'),
  oled('oled'),
  midnightBlue('midnight_blue'),
  graphite('graphite'),
  nord('nord'),
  violet('violet'),
  emerald('emerald');

  const AppThemeMode(this.storageKey);
  final String storageKey;

  static AppThemeMode fromStorage(String? raw) {
    for (final mode in AppThemeMode.values) {
      if (mode.storageKey == raw || mode.name == raw) return mode;
    }
    return AppThemeMode.dark;
  }
}

enum AppFontFamily {
  googleSans('google_sans', 'Google Sans'),
  jetbrainsMono('jetbrains_mono', 'JetBrains Mono');

  const AppFontFamily(this.storageKey, this.fontFamilyName);
  final String storageKey;
  final String fontFamilyName;

  static AppFontFamily fromStorage(String? raw) {
    for (final f in AppFontFamily.values) {
      if (f.storageKey == raw || f.name == raw || f.fontFamilyName == raw) {
        return f;
      }
    }
    return AppFontFamily.googleSans;
  }
}

@immutable
class VexumiPalette extends ThemeExtension<VexumiPalette> {
  const VexumiPalette({
    required this.mode,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.surfaceHover,
    required this.border,
    required this.borderSubtle,
    required this.primary,
    required this.primaryMuted,
    required this.onPrimary,
    required this.secondary,
    required this.success,
    required this.warning,
    required this.danger,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.videoClip,
    required this.imageClip,
    required this.audioClip,
    required this.textClip,
    required this.playhead,
    required this.snapGuide,
    required this.trackLockedBg,
  });

  final AppThemeMode mode;
  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color surfaceHover;
  final Color border;
  final Color borderSubtle;
  final Color primary;
  final Color primaryMuted;
  final Color onPrimary;
  final Color secondary;
  final Color success;
  final Color warning;
  final Color danger;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color videoClip;
  final Color imageClip;
  final Color audioClip;
  final Color textClip;
  final Color playhead;
  final Color snapGuide;
  final Color trackLockedBg;

  bool get isLight => mode == AppThemeMode.light;

  /// Translucent hover overlay for standard unselected surfaces.
  Color get hoverOverlay =>
      textPrimary.withValues(alpha: isLight ? 0.06 : 0.08);

  /// Translucent pressed overlay for standard unselected surfaces.
  Color get pressedOverlay =>
      textPrimary.withValues(alpha: isLight ? 0.11 : 0.14);

  /// Focus ring / highlight overlay.
  Color get focusOverlay => primary.withValues(alpha: 0.18);

  /// Hover overlay on solid [primary] selected controls (keeps accent vibrant).
  Color get selectedHoverOverlay =>
      onPrimary.withValues(alpha: isLight ? 0.14 : 0.16);

  /// Pressed overlay on solid [primary] selected controls.
  Color get selectedPressedOverlay =>
      onPrimary.withValues(alpha: isLight ? 0.24 : 0.26);

  /// Hover overlay on [primaryMuted] selected controls (tabs, cards, toggles).
  Color get selectedMutedHoverOverlay =>
      primary.withValues(alpha: isLight ? 0.14 : 0.18);

  /// Pressed overlay on [primaryMuted] selected controls.
  Color get selectedMutedPressedOverlay =>
      primary.withValues(alpha: isLight ? 0.22 : 0.28);

  Color get disabledForeground => textMuted.withValues(alpha: 0.45);
  Color get disabledBackground => surfaceElevated.withValues(alpha: 0.55);

  static const dark = VexumiPalette(
    mode: AppThemeMode.dark,
    background: Color(0xFF0E1116),
    surface: Color(0xFF151921),
    surfaceElevated: Color(0xFF1D222D),
    surfaceHover: Color(0xFF262C3A),
    border: Color(0xFF2B3242),
    borderSubtle: Color(0xFF202532),
    primary: Color(0xFF00C2FF),
    primaryMuted: Color(0x2E00C2FF),
    onPrimary: Color(0xFF041016),
    secondary: Color(0xFF2563EB),
    success: Color(0xFF10B981),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFEF4444),
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFF94A3B8),
    textMuted: Color(0xFF64748B),
    videoClip: Color(0xFF2563EB),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF3B5C),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF0B0D12),
  );

  static const light = VexumiPalette(
    mode: AppThemeMode.light,
    background: Color(0xFFF3F5F8),
    surface: Color(0xFFFFFFFF),
    surfaceElevated: Color(0xFFEBEEF4),
    surfaceHover: Color(0xFFE0E5EE),
    border: Color(0xFFCFD6E2),
    borderSubtle: Color(0xFFE2E7F0),
    primary: Color(0xFF0284C7),
    primaryMuted: Color(0x240284C7),
    onPrimary: Color(0xFFFFFFFF),
    secondary: Color(0xFF2563EB),
    success: Color(0xFF059669),
    warning: Color(0xFFD97706),
    danger: Color(0xFFDC2626),
    textPrimary: Color(0xFF0F172A),
    textSecondary: Color(0xFF475569),
    textMuted: Color(0xFF64748B),
    videoClip: Color(0xFF2563EB),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFE11D48),
    snapGuide: Color(0xFFCA8A04),
    trackLockedBg: Color(0xFFE6EAF2),
  );

  static const oled = VexumiPalette(
    mode: AppThemeMode.oled,
    background: Color(0xFF000000),
    surface: Color(0xFF050507),
    surfaceElevated: Color(0xFF0C0D11),
    surfaceHover: Color(0xFF161820),
    border: Color(0xFF242936),
    borderSubtle: Color(0xFF151821),
    primary: Color(0xFF00C2FF),
    primaryMuted: Color(0x3300C2FF),
    onPrimary: Color(0xFF000000),
    secondary: Color(0xFF38BDF8),
    success: Color(0xFF10B981),
    warning: Color(0xFFFBBF24),
    danger: Color(0xFFF87171),
    textPrimary: Color(0xFFF8FAFC),
    textSecondary: Color(0xFFA1A1AA),
    textMuted: Color(0xFF71717A),
    videoClip: Color(0xFF2563EB),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF3B5C),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF040406),
  );

  static const midnightBlue = VexumiPalette(
    mode: AppThemeMode.midnightBlue,
    background: Color(0xFF0A1020),
    surface: Color(0xFF10192D),
    surfaceElevated: Color(0xFF17233D),
    surfaceHover: Color(0xFF213152),
    border: Color(0xFF283B60),
    borderSubtle: Color(0xFF1B2945),
    primary: Color(0xFF38BDF8),
    primaryMuted: Color(0x2E38BDF8),
    onPrimary: Color(0xFF04131E),
    secondary: Color(0xFF3B82F6),
    success: Color(0xFF10B981),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFF87171),
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFF93A8C8),
    textMuted: Color(0xFF607699),
    videoClip: Color(0xFF2563EB),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF4769),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF080D1A),
  );

  static const graphite = VexumiPalette(
    mode: AppThemeMode.graphite,
    background: Color(0xFF151618),
    surface: Color(0xFF1C1D20),
    surfaceElevated: Color(0xFF25262B),
    surfaceHover: Color(0xFF303238),
    border: Color(0xFF383A42),
    borderSubtle: Color(0xFF2A2C32),
    primary: Color(0xFF60A5FA),
    primaryMuted: Color(0x2E60A5FA),
    onPrimary: Color(0xFF0A1220),
    secondary: Color(0xFF3B82F6),
    success: Color(0xFF22C55E),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFEF4444),
    textPrimary: Color(0xFFF4F4F5),
    textSecondary: Color(0xFFA1A1AA),
    textMuted: Color(0xFF71717A),
    videoClip: Color(0xFF3B82F6),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF4D67),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF111214),
  );

  static const nord = VexumiPalette(
    mode: AppThemeMode.nord,
    background: Color(0xFF242933),
    surface: Color(0xFF2E3440),
    surfaceElevated: Color(0xFF3B4252),
    surfaceHover: Color(0xFF434C5E),
    border: Color(0xFF4C566A),
    borderSubtle: Color(0xFF373E4D),
    primary: Color(0xFF88C0D0),
    primaryMuted: Color(0x3088C0D0),
    onPrimary: Color(0xFF1A222B),
    secondary: Color(0xFF5E81AC),
    success: Color(0xFFA3BE8C),
    warning: Color(0xFFEBCB8B),
    danger: Color(0xFFBF616A),
    textPrimary: Color(0xFFECEFF4),
    textSecondary: Color(0xFFD8DEE9),
    textMuted: Color(0xFF8A96AD),
    videoClip: Color(0xFF5E81AC),
    imageClip: Color(0xFF81A1C1),
    audioClip: Color(0xFF5E9A7E),
    textClip: Color(0xFFD08770),
    playhead: Color(0xFFEF5A6F),
    snapGuide: Color(0xFFEBCB8B),
    trackLockedBg: Color(0xFF1F242D),
  );

  static const violet = VexumiPalette(
    mode: AppThemeMode.violet,
    background: Color(0xFF100D18),
    surface: Color(0xFF171324),
    surfaceElevated: Color(0xFF211B33),
    surfaceHover: Color(0xFF2C2444),
    border: Color(0xFF372D54),
    borderSubtle: Color(0xFF26203B),
    primary: Color(0xFFA78BFA),
    primaryMuted: Color(0x30A78BFA),
    onPrimary: Color(0xFF130B24),
    secondary: Color(0xFF8B5CF6),
    success: Color(0xFF10B981),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFF43F5E),
    textPrimary: Color(0xFFF5F3FF),
    textSecondary: Color(0xFFB4A9D6),
    textMuted: Color(0xFF7B6FA0),
    videoClip: Color(0xFF6D4AFF),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF4D79),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF0C0A12),
  );

  static const emerald = VexumiPalette(
    mode: AppThemeMode.emerald,
    background: Color(0xFF0A1310),
    surface: Color(0xFF101D18),
    surfaceElevated: Color(0xFF172922),
    surfaceHover: Color(0xFF20382E),
    border: Color(0xFF274539),
    borderSubtle: Color(0xFF1A3027),
    primary: Color(0xFF10B981),
    primaryMuted: Color(0x2E10B981),
    onPrimary: Color(0xFF041710),
    secondary: Color(0xFF34D399),
    success: Color(0xFF22C55E),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFEF4444),
    textPrimary: Color(0xFFECFDF5),
    textSecondary: Color(0xFF94BFA9),
    textMuted: Color(0xFF5F8A75),
    videoClip: Color(0xFF0D9488),
    imageClip: Color(0xFF0284C7),
    audioClip: Color(0xFF059669),
    textClip: Color(0xFFD97706),
    playhead: Color(0xFFFF4769),
    snapGuide: Color(0xFFFACC15),
    trackLockedBg: Color(0xFF070F0C),
  );

  static VexumiPalette forMode(AppThemeMode mode) {
    return switch (mode) {
      AppThemeMode.dark => dark,
      AppThemeMode.light => light,
      AppThemeMode.oled => oled,
      AppThemeMode.midnightBlue => midnightBlue,
      AppThemeMode.graphite => graphite,
      AppThemeMode.nord => nord,
      AppThemeMode.violet => violet,
      AppThemeMode.emerald => emerald,
    };
  }

  @override
  VexumiPalette copyWith({
    AppThemeMode? mode,
    Color? background,
    Color? surface,
    Color? surfaceElevated,
    Color? surfaceHover,
    Color? border,
    Color? borderSubtle,
    Color? primary,
    Color? primaryMuted,
    Color? onPrimary,
    Color? secondary,
    Color? success,
    Color? warning,
    Color? danger,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? videoClip,
    Color? imageClip,
    Color? audioClip,
    Color? textClip,
    Color? playhead,
    Color? snapGuide,
    Color? trackLockedBg,
  }) {
    return VexumiPalette(
      mode: mode ?? this.mode,
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      border: border ?? this.border,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      primary: primary ?? this.primary,
      primaryMuted: primaryMuted ?? this.primaryMuted,
      onPrimary: onPrimary ?? this.onPrimary,
      secondary: secondary ?? this.secondary,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      danger: danger ?? this.danger,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      videoClip: videoClip ?? this.videoClip,
      imageClip: imageClip ?? this.imageClip,
      audioClip: audioClip ?? this.audioClip,
      textClip: textClip ?? this.textClip,
      playhead: playhead ?? this.playhead,
      snapGuide: snapGuide ?? this.snapGuide,
      trackLockedBg: trackLockedBg ?? this.trackLockedBg,
    );
  }

  @override
  VexumiPalette lerp(ThemeExtension<VexumiPalette>? other, double t) {
    if (other is! VexumiPalette) return this;
    return VexumiPalette(
      mode: t < 0.5 ? mode : other.mode,
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      surfaceHover: Color.lerp(surfaceHover, other.surfaceHover, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderSubtle: Color.lerp(borderSubtle, other.borderSubtle, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      primaryMuted: Color.lerp(primaryMuted, other.primaryMuted, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      secondary: Color.lerp(secondary, other.secondary, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      videoClip: Color.lerp(videoClip, other.videoClip, t)!,
      imageClip: Color.lerp(imageClip, other.imageClip, t)!,
      audioClip: Color.lerp(audioClip, other.audioClip, t)!,
      textClip: Color.lerp(textClip, other.textClip, t)!,
      playhead: Color.lerp(playhead, other.playhead, t)!,
      snapGuide: Color.lerp(snapGuide, other.snapGuide, t)!,
      trackLockedBg: Color.lerp(trackLockedBg, other.trackLockedBg, t)!,
    );
  }
}

class VexumiColors {
  VexumiColors._();

  static VexumiPalette _active = VexumiPalette.dark;

  static void setActiveMode(AppThemeMode mode) {
    _active = VexumiPalette.forMode(mode);
  }

  static VexumiPalette of(BuildContext context) {
    return Theme.of(context).extension<VexumiPalette>() ?? _active;
  }

  static Color get background => _active.background;
  static Color get surface => _active.surface;
  static Color get surfaceElevated => _active.surfaceElevated;
  static Color get surfaceHover => _active.surfaceHover;
  static Color get border => _active.border;
  static Color get borderSubtle => _active.borderSubtle;

  static Color get primary => _active.primary;
  static Color get primaryMuted => _active.primaryMuted;
  static Color get onPrimary => _active.onPrimary;
  static Color get secondary => _active.secondary;
  static Color get success => _active.success;
  static Color get warning => _active.warning;
  static Color get danger => _active.danger;

  static Color get textPrimary => _active.textPrimary;
  static Color get textSecondary => _active.textSecondary;
  static Color get textMuted => _active.textMuted;

  static Color get videoClip => _active.videoClip;
  static Color get imageClip => _active.imageClip;
  static Color get audioClip => _active.audioClip;
  static Color get textClip => _active.textClip;
  static Color get playhead => _active.playhead;
  static Color get snapGuide => _active.snapGuide;
  static Color get trackLockedBg => _active.trackLockedBg;
}

class VexumiSpacing {
  VexumiSpacing._();

  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double radiusSm = 6;
  static const double radiusMd = 10;
  static const double radiusLg = 14;
}

final Map<(AppThemeMode, AppFontFamily), ThemeData> _vexumiThemeCache =
    <(AppThemeMode, AppFontFamily), ThemeData>{};

ThemeData buildVexumiTheme({
  AppThemeMode themeMode = AppThemeMode.dark,
  AppFontFamily fontFamily = AppFontFamily.googleSans,
}) {
  VexumiColors.setActiveMode(themeMode);
  final key = (themeMode, fontFamily);
  final cached = _vexumiThemeCache[key];
  if (cached != null) return cached;
  final theme = _createVexumiTheme(
    themeMode: themeMode,
    fontFamily: fontFamily,
  );
  _vexumiThemeCache[key] = theme;
  return theme;
}

ThemeData _createVexumiTheme({
  required AppThemeMode themeMode,
  required AppFontFamily fontFamily,
}) {
  final p = VexumiPalette.forMode(themeMode);
  final isLight = themeMode == AppThemeMode.light;
  final brightness = isLight ? Brightness.light : Brightness.dark;
  final resolvedFont = fontFamily.fontFamilyName;

  final baseScheme = ColorScheme(
    brightness: brightness,
    primary: p.primary,
    onPrimary: p.onPrimary,
    primaryContainer: p.primaryMuted,
    onPrimaryContainer: p.textPrimary,
    secondary: p.primary,
    onSecondary: p.onPrimary,
    secondaryContainer: p.primaryMuted,
    onSecondaryContainer: p.textPrimary,
    tertiary: p.secondary,
    onTertiary: Colors.white,
    tertiaryContainer: p.primaryMuted,
    onTertiaryContainer: p.textPrimary,
    error: p.danger,
    onError: Colors.white,
    errorContainer: p.danger.withValues(alpha: 0.18),
    onErrorContainer: p.danger,
    surface: p.surface,
    onSurface: p.textPrimary,
    onSurfaceVariant: p.textSecondary,
    surfaceContainerHighest: p.surfaceElevated,
    surfaceContainerHigh: p.surfaceElevated,
    surfaceContainer: p.surface,
    surfaceContainerLow: p.background,
    surfaceContainerLowest: p.background,
    surfaceTint: Colors.transparent,
    outline: p.border,
    outlineVariant: p.borderSubtle,
  );

  TextStyle ts({
    required double size,
    FontWeight weight = FontWeight.w400,
    Color? color,
    double? height,
    double? letterSpacing,
  }) {
    return TextStyle(
      fontFamily: resolvedFont,
      fontSize: size,
      fontWeight: weight,
      color: color ?? p.textPrimary,
      height: height,
      letterSpacing: letterSpacing,
    );
  }

  final fullTextTheme = TextTheme(
    displayLarge: ts(size: 32, weight: FontWeight.w700),
    displayMedium: ts(size: 28, weight: FontWeight.w700),
    displaySmall: ts(size: 24, weight: FontWeight.w700),
    headlineLarge: ts(size: 22, weight: FontWeight.w700),
    headlineMedium: ts(size: 20, weight: FontWeight.w700),
    headlineSmall: ts(size: 18, weight: FontWeight.w700),
    titleLarge: ts(size: 16, weight: FontWeight.w600),
    titleMedium: ts(size: 13.5, weight: FontWeight.w500),
    titleSmall: ts(size: 12.5, weight: FontWeight.w600),
    bodyLarge: ts(size: 13.5, weight: FontWeight.w400),
    bodyMedium: ts(size: 13, weight: FontWeight.w400),
    bodySmall: ts(size: 12, weight: FontWeight.w400, color: p.textSecondary),
    labelLarge: ts(size: 13, weight: FontWeight.w600),
    labelMedium: ts(size: 12, weight: FontWeight.w500, color: p.textSecondary),
    labelSmall: ts(size: 11, weight: FontWeight.w500, color: p.textMuted),
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    fontFamily: resolvedFont,
    scaffoldBackgroundColor: p.background,
    canvasColor: p.surfaceElevated,
    colorScheme: baseScheme,
    dividerColor: p.border,
    cardColor: p.surfaceElevated,
    splashColor: p.primary.withValues(alpha: 0.16),
    highlightColor: p.pressedOverlay,
    hoverColor: p.hoverOverlay,
    focusColor: p.focusOverlay,
    textTheme: fullTextTheme,
    iconTheme: IconThemeData(
      color: p.textSecondary,
      size: 18,
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: p.textSecondary,
        disabledForegroundColor: p.disabledForeground,
        hoverColor: p.hoverOverlay,
        focusColor: p.focusOverlay,
        highlightColor: p.pressedOverlay,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        ),
      ).copyWith(
        animationDuration: Duration.zero,
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return Colors.transparent;
          if (states.contains(WidgetState.selected)) {
            if (states.contains(WidgetState.pressed)) {
              return p.selectedMutedPressedOverlay;
            }
            if (states.contains(WidgetState.hovered)) {
              return p.selectedMutedHoverOverlay;
            }
          }
          if (states.contains(WidgetState.pressed)) return p.pressedOverlay;
          if (states.contains(WidgetState.hovered)) return p.hoverOverlay;
          if (states.contains(WidgetState.focused)) return p.focusOverlay;
          return Colors.transparent;
        }),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: p.primary,
        foregroundColor: p.onPrimary,
        disabledBackgroundColor: p.disabledBackground,
        disabledForegroundColor: p.disabledForeground,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        textStyle: ts(size: 13, weight: FontWeight.w600, color: p.onPrimary),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        ),
      ).copyWith(
        animationDuration: Duration.zero,
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return Colors.transparent;
          if (states.contains(WidgetState.pressed)) {
            return p.selectedPressedOverlay;
          }
          if (states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.focused)) {
            return p.selectedHoverOverlay;
          }
          return Colors.transparent;
        }),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: p.textPrimary,
        disabledForegroundColor: p.disabledForeground,
        side: BorderSide(color: p.border),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        textStyle: ts(size: 13, weight: FontWeight.w500),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        ),
      ).copyWith(
        animationDuration: Duration.zero,
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return Colors.transparent;
          if (states.contains(WidgetState.pressed)) return p.pressedOverlay;
          if (states.contains(WidgetState.hovered)) return p.hoverOverlay;
          if (states.contains(WidgetState.focused)) return p.focusOverlay;
          return Colors.transparent;
        }),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: p.textPrimary,
        disabledForegroundColor: p.disabledForeground,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        textStyle: ts(size: 13, weight: FontWeight.w500),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        ),
      ).copyWith(
        animationDuration: Duration.zero,
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return Colors.transparent;
          if (states.contains(WidgetState.pressed)) return p.pressedOverlay;
          if (states.contains(WidgetState.hovered)) return p.hoverOverlay;
          if (states.contains(WidgetState.focused)) return p.focusOverlay;
          return Colors.transparent;
        }),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        animationDuration: Duration.zero,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        ),
        textStyle: WidgetStatePropertyAll(
          ts(size: 12.5, weight: FontWeight.w600),
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return p.disabledBackground;
          }
          if (states.contains(WidgetState.selected)) {
            return p.primaryMuted;
          }
          if (states.contains(WidgetState.hovered)) {
            return p.surfaceHover;
          }
          return p.surfaceElevated;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return p.disabledForeground;
          }
          if (states.contains(WidgetState.selected)) {
            return p.primary;
          }
          return p.textSecondary;
        }),
        iconColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return p.disabledForeground;
          }
          if (states.contains(WidgetState.selected)) {
            return p.primary;
          }
          return p.textSecondary;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected) ||
              states.contains(WidgetState.focused)) {
            return BorderSide(color: p.primary, width: 1.2);
          }
          return BorderSide(color: p.border);
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return Colors.transparent;
          if (states.contains(WidgetState.selected)) {
            if (states.contains(WidgetState.pressed)) {
              return p.selectedMutedPressedOverlay;
            }
            if (states.contains(WidgetState.hovered)) {
              return p.selectedMutedHoverOverlay;
            }
          }
          if (states.contains(WidgetState.pressed)) return p.pressedOverlay;
          if (states.contains(WidgetState.hovered)) return p.hoverOverlay;
          if (states.contains(WidgetState.focused)) return p.focusOverlay;
          return Colors.transparent;
        }),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
          ),
        ),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return p.onPrimary;
        return p.textSecondary;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return p.primary;
        return p.surfaceElevated;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return p.primary;
        return p.border;
      }),
      overlayColor: WidgetStatePropertyAll(p.primaryMuted),
    ),
    radioTheme: RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return p.primary;
        return p.textSecondary;
      }),
      overlayColor: WidgetStatePropertyAll(p.primaryMuted),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return p.primary;
        return Colors.transparent;
      }),
      checkColor: WidgetStatePropertyAll(p.onPrimary),
      side: BorderSide(color: p.border, width: 1.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
    ),
    dropdownMenuTheme: DropdownMenuThemeData(
      textStyle: ts(size: 13),
      menuStyle: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(p.surfaceElevated),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        side: WidgetStatePropertyAll(BorderSide(color: p.border)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
          ),
        ),
      ),
    ),
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(p.surfaceElevated),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        side: WidgetStatePropertyAll(BorderSide(color: p.border)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
          ),
        ),
      ),
    ),
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        animationDuration: Duration.zero,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm),
          ),
        ),
        textStyle: WidgetStatePropertyAll(ts(size: 13)),
        foregroundColor: WidgetStatePropertyAll(p.textPrimary),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return p.pressedOverlay;
          if (states.contains(WidgetState.hovered)) return p.hoverOverlay;
          if (states.contains(WidgetState.focused)) return p.focusOverlay;
          return Colors.transparent;
        }),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: p.surface,
      indicatorColor: p.primaryMuted,
      surfaceTintColor: Colors.transparent,
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return ts(
          size: 11.5,
          weight: selected ? FontWeight.w600 : FontWeight.w400,
          color: selected ? p.primary : p.textSecondary,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: 20,
          color: selected ? p.primary : p.textSecondary,
        );
      }),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: p.surfaceElevated,
      selectedColor: p.primaryMuted,
      disabledColor: p.surface,
      surfaceTintColor: Colors.transparent,
      checkmarkColor: p.primary,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      labelStyle: ts(size: 12),
      secondaryLabelStyle: ts(size: 12, color: p.primary),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected) ||
            states.contains(WidgetState.focused)) {
          return BorderSide(color: p.primary);
        }
        return BorderSide(color: p.border);
      }),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm),
      ),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: p.textSecondary,
      textColor: p.textPrimary,
      selectedColor: p.primary,
      selectedTileColor: p.primaryMuted,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
      ),
      titleTextStyle: ts(size: 13, weight: FontWeight.w500),
      subtitleTextStyle: ts(size: 11.5, color: p.textSecondary),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.surfaceElevated,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: ts(size: 16, weight: FontWeight.w600),
      contentTextStyle: ts(size: 13),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
        side: BorderSide(color: p.border),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.surfaceElevated,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
      textStyle: ts(size: 13),
      labelTextStyle: WidgetStatePropertyAll(ts(size: 13)),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusMd),
        side: BorderSide(color: p.border),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.surfaceElevated,
      contentTextStyle: ts(size: 13),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        side: BorderSide(color: p.border),
      ),
      behavior: SnackBarBehavior.floating,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.surface,
      labelStyle: ts(size: 13, color: p.textSecondary),
      hintStyle: ts(size: 13, color: p.textMuted),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        borderSide: BorderSide(color: p.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        borderSide: BorderSide(color: p.primary, width: 1.5),
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
        borderSide: BorderSide(color: p.border),
      ),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: p.primary,
      inactiveTrackColor: p.surfaceHover,
      thumbColor: p.primary,
      overlayColor: p.primaryMuted,
      trackHeight: 3,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 350),
      decoration: BoxDecoration(
        color: p.surfaceElevated,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: p.border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isLight ? 0.12 : 0.4),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      textStyle: ts(size: 12),
    ),
    dividerTheme: DividerThemeData(
      color: p.borderSubtle,
      thickness: 1,
    ),
    extensions: <ThemeExtension<dynamic>>[p],
  );
}
