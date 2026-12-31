import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';
import 'vexumi_switch.dart';

class CompactSwitchTile extends StatelessWidget {
  const CompactSwitchTile({
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.leading,
    this.outlined = true,
    super.key,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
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
            minLeadingWidth: leading == null ? 0 : 24,
            horizontalTitleGap: leading == null ? 6 : 10,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 2,
            ),
            hoverColor: value ? c.selectedMutedHoverOverlay : c.hoverOverlay,
            focusColor: c.focusOverlay,
            leading: leading,
            title: Text(
              title,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: value ? FontWeight.w600 : FontWeight.w500,
                color: onChanged == null
                    ? c.disabledForeground
                    : (value ? c.textPrimary : c.textSecondary),
              ),
            ),
            subtitle: subtitle == null
                ? null
                : Text(
                    subtitle!,
                    style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                  ),
            enabled: onChanged != null,
            onTap: onChanged == null ? null : () => onChanged!(!value),
            trailing: VexumiSwitch(
              value: value,
              onChanged: onChanged,
              interactive: false,
            ),
          ),
        ),
      ),
    );
  }
}
