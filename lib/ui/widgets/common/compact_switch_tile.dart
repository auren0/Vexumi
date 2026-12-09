import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';

class CompactSwitchTile extends StatelessWidget {
  const CompactSwitchTile({
    required this.title,
    required this.value,
    required this.onChanged,
    this.outlined = true,
    super.key,
  });

  final String title;
  final bool outlined;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Material(
      color: outlined
          ? (value ? c.primaryMuted : c.surfaceElevated)
          : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: !outlined
            ? BorderSide.none
            : BorderSide(
                color: value
                    ? c.primary.withValues(alpha: 0.45)
                    : c.borderSubtle,
              ),
      ),
      clipBehavior: Clip.antiAlias,
      child: MergeSemantics(
        child: Semantics(
          checked: value,
          enabled: onChanged != null,
          child: ListTile(
            dense: true,
            minTileHeight: 44,
            minLeadingWidth: 0,
            horizontalTitleGap: 6,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 0,
            ),
            hoverColor: value ? c.selectedMutedHoverOverlay : c.hoverOverlay,
            title: Text(
              title,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: value ? FontWeight.w600 : FontWeight.w500,
                color: value ? c.textPrimary : c.textSecondary,
              ),
            ),
            enabled: onChanged != null,
            focusColor: c.selectedMutedHoverOverlay,
            onTap: onChanged == null ? null : () => onChanged!(!value),
            trailing: ExcludeSemantics(
              child: ExcludeFocus(
                child: IgnorePointer(
                  child: Transform.scale(
                    scaleX: 36 / 52,
                    scaleY: 20 / 32,
                    child: Switch(
                      value: value,
                      onChanged: onChanged,
                      thumbColor: WidgetStateProperty.resolveWith(
                        (states) => states.contains(WidgetState.disabled)
                            ? c.textMuted
                            : value
                            ? c.onPrimary
                            : c.textSecondary,
                      ),
                      trackColor: WidgetStateProperty.resolveWith(
                        (states) =>
                            value && !states.contains(WidgetState.disabled)
                            ? c.primary
                            : c.surface,
                      ),
                      trackOutlineColor: WidgetStatePropertyAll(c.borderSubtle),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
