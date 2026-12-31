import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';

/// Standard compact switch used across Vexumi Studio.
///
/// Visual track dimensions are [trackWidth] x [trackHeight] (36x20 px),
/// achieved by scaling Material 3's 52x32 Switch while keeping a comfortable
/// hit area when [interactive] is true.
class VexumiSwitch extends StatelessWidget {
  const VexumiSwitch({
    required this.value,
    required this.onChanged,
    this.semanticLabel,
    this.interactive = true,
    super.key,
  });

  static const double trackWidth = 36;
  static const double trackHeight = 20;
  static const double scaleX = trackWidth / 52;
  static const double scaleY = trackHeight / 32;

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  /// When false (e.g. inside [CompactSwitchTile]), pointer, focus, and
  /// semantics are handled by the parent tile so this widget only renders
  /// the visual indicator.
  final bool interactive;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final scaled = Transform.scale(
      scaleX: scaleX,
      scaleY: scaleY,
      child: Switch(
        value: value,
        onChanged: onChanged,
        materialTapTargetSize: interactive
            ? MaterialTapTargetSize.padded
            : MaterialTapTargetSize.shrinkWrap,
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return c.disabledForeground;
          }
          return value ? c.onPrimary : c.textSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return c.disabledBackground;
          }
          return value ? c.primary : c.surface;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return c.borderSubtle;
          }
          return value ? c.primary : c.border;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return Colors.transparent;
          }
          if (states.contains(WidgetState.pressed)) {
            return value ? c.selectedMutedPressedOverlay : c.pressedOverlay;
          }
          if (states.contains(WidgetState.hovered)) {
            return value ? c.selectedMutedHoverOverlay : c.hoverOverlay;
          }
          if (states.contains(WidgetState.focused)) {
            return c.focusOverlay;
          }
          return Colors.transparent;
        }),
      ),
    );

    if (!interactive) {
      return ExcludeSemantics(
        child: ExcludeFocus(
          child: IgnorePointer(child: scaled),
        ),
      );
    }

    final target = ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 44, minHeight: 36),
      child: Center(widthFactor: 1, heightFactor: 1, child: scaled),
    );

    if (semanticLabel == null || semanticLabel!.isEmpty) {
      return target;
    }

    return Semantics(
      label: semanticLabel,
      toggled: value,
      enabled: onChanged != null,
      child: ExcludeSemantics(child: target),
    );
  }
}
