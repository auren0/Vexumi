import 'package:flutter/material.dart';
import '../../../core/theme/vexumi_theme.dart';

PopupMenuItem<T> buildVexumiPopupMenuItem<T>({
  required T value,
  required IconData icon,
  required String label,
  String? shortcut,
  bool enabled = true,
  bool isDanger = false,
}) {
  return PopupMenuItem<T>(
    value: value,
    enabled: enabled,
    height: 36,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: _VexumiMenuItemRow(
      icon: icon,
      label: label,
      shortcut: shortcut,
      enabled: enabled,
      isDanger: isDanger,
    ),
  );
}

class _VexumiMenuItemRow extends StatelessWidget {
  const _VexumiMenuItemRow({
    required this.icon,
    required this.label,
    this.shortcut,
    required this.enabled,
    required this.isDanger,
  });

  final IconData icon;
  final String label;
  final String? shortcut;
  final bool enabled;
  final bool isDanger;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final fontFamily = Theme.of(context).textTheme.bodyMedium?.fontFamily;
    final fg = !enabled
        ? c.textMuted.withValues(alpha: 0.45)
        : (isDanger ? c.danger : c.textPrimary);
    final iconColor = !enabled
        ? c.textMuted.withValues(alpha: 0.45)
        : (isDanger ? c.danger : c.textSecondary);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 17, color: iconColor),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: fontFamily,
              fontSize: 13,
              fontWeight: isDanger ? FontWeight.w600 : FontWeight.w400,
              color: fg,
            ),
          ),
        ),
        if (shortcut != null && shortcut!.isNotEmpty) ...[
          const SizedBox(width: 16),
          Text(
            shortcut!,
            style: TextStyle(
              fontFamily: fontFamily,
              fontSize: 11,
              color: !enabled
                  ? c.textMuted.withValues(alpha: 0.35)
                  : c.textMuted,
            ),
          ),
        ],
      ],
    );
  }
}
