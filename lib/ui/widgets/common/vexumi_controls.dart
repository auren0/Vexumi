import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';

/// Shared rounded interactive surface for chips, tool toggles, and compact
/// selectable pills across Vexumi Studio.
///
/// Always places [Material] with [Clip.antiAlias] around [InkWell] and keeps
/// [padding] inside the [InkWell] so selected, hover, pressed, and focus
/// highlights match the exact element shape and stay completely inside it.
class VexumiSelectablePill extends StatelessWidget {
  const VexumiSelectablePill({
    required this.selected,
    required this.onTap,
    required this.child,
    this.borderRadius = VexumiSpacing.radiusSm,
    this.padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    this.outlined = true,
    this.selectedColor,
    this.unselectedColor = Colors.transparent,
    this.selectedBorderColor,
    this.unselectedBorderColor,
    this.selectedHoverColor,
    this.selectedPressedColor,
    this.inkWellKey,
    this.tooltip,
    this.semanticLabel,
    this.semanticButton = true,
    this.excludeChildSemantics = false,
    this.minWidth,
    this.minHeight,
    super.key,
  });

  final bool selected;
  final VoidCallback? onTap;
  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final bool outlined;
  final Color? selectedColor;
  final Color unselectedColor;
  final Color? selectedBorderColor;
  final Color? unselectedBorderColor;
  final Color? selectedHoverColor;
  final Color? selectedPressedColor;
  final Key? inkWellKey;
  final String? tooltip;
  final String? semanticLabel;
  final bool semanticButton;
  final bool excludeChildSemantics;
  final double? minWidth;
  final double? minHeight;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final radius = BorderRadius.circular(borderRadius);
    final bg = selected ? (selectedColor ?? c.primaryMuted) : unselectedColor;
    final borderSide = outlined
        ? BorderSide(
            color: selected
                ? (selectedBorderColor ?? c.primary)
                : (unselectedBorderColor ?? c.borderSubtle),
          )
        : BorderSide.none;

    Widget content = Padding(
      padding: padding,
      child: excludeChildSemantics ? ExcludeSemantics(child: child) : child,
    );
    if (minWidth != null || minHeight != null) {
      content = ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: minWidth ?? 0,
          minHeight: minHeight ?? 0,
        ),
        child: Center(widthFactor: 1, heightFactor: 1, child: content),
      );
    }

    Widget interactive = Material(
      color: bg,
      shape: RoundedRectangleBorder(borderRadius: radius, side: borderSide),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: inkWellKey,
        borderRadius: radius,
        hoverColor: selected
            ? (selectedHoverColor ?? c.selectedMutedHoverOverlay)
            : c.hoverOverlay,
        highlightColor: selected
            ? (selectedPressedColor ?? c.selectedMutedPressedOverlay)
            : c.pressedOverlay,
        splashColor: selected
            ? (selectedPressedColor ?? c.selectedMutedPressedOverlay)
            : c.primaryMuted,
        focusColor: c.focusOverlay,
        onTap: onTap,
        child: content,
      ),
    );

    if (tooltip != null && tooltip!.isNotEmpty) {
      interactive = Tooltip(
        message: tooltip!,
        excludeFromSemantics: semanticLabel != null,
        child: interactive,
      );
    }

    if (semanticLabel != null) {
      return MergeSemantics(
        child: Semantics(
          button: semanticButton,
          selected: selected,
          enabled: onTap != null,
          label: semanticLabel,
          child: interactive,
        ),
      );
    }

    return interactive;
  }
}

/// Option descriptor for [VexumiSegmentedToggle].
class VexumiSegmentOption<T> {
  const VexumiSegmentOption({
    required this.value,
    required this.icon,
    required this.tooltip,
    this.selectedIcon,
    this.label,
    this.itemKey,
  });

  final T value;
  final IconData icon;
  final IconData? selectedIcon;
  final String? label;
  final String tooltip;
  final Key? itemKey;
}

/// Compact capsule segmented toggle whose selected, hover, pressed, and focus
/// highlights match the rounded inner segment shape and stay cleanly inset
/// inside the outer border.
class VexumiSegmentedToggle<T> extends StatelessWidget {
  const VexumiSegmentedToggle({
    required this.value,
    required this.options,
    required this.onChanged,
    this.height = 38,
    this.borderRadius = VexumiSpacing.radiusSm + 2,
    this.iconSize = 18,
    super.key,
  });

  final T value;
  final List<VexumiSegmentOption<T>> options;
  final ValueChanged<T> onChanged;
  final double height;
  final double borderRadius;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final outerRadius = BorderRadius.circular(borderRadius);
    final innerRadius = (borderRadius - 3).clamp(4.0, borderRadius);
    final segmentHeight = (height - 6).clamp(24.0, height);

    return Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: outerRadius,
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        height: height,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < options.length; i++) ...[
                if (i > 0) const SizedBox(width: 2),
                _buildOption(context, c, options[i], innerRadius, segmentHeight),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOption(
    BuildContext context,
    VexumiPalette c,
    VexumiSegmentOption<T> opt,
    double innerRadius,
    double segmentHeight,
  ) {
    final selected = opt.value == value;
    final hasLabel = opt.label != null && opt.label!.isNotEmpty;
    return VexumiSelectablePill(
      selected: selected,
      onTap: () => onChanged(opt.value),
      borderRadius: innerRadius,
      minWidth: hasLabel ? 0 : 34,
      minHeight: segmentHeight,
      padding: EdgeInsets.symmetric(horizontal: hasLabel ? 9 : 8),
      selectedBorderColor: c.primary.withValues(alpha: 0.45),
      unselectedBorderColor: Colors.transparent,
      tooltip: opt.tooltip,
      semanticLabel: opt.tooltip,
      excludeChildSemantics: true,
      inkWellKey: opt.itemKey,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            selected ? (opt.selectedIcon ?? opt.icon) : opt.icon,
            size: iconSize,
            color: selected ? c.primary : c.textMuted,
          ),
          if (hasLabel) ...[
            const SizedBox(width: 5),
            Text(
              opt.label!,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? c.primary : c.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Unified dropdown button with rounded hover and focus highlights that match
/// the control shape and keep comfortable inner padding around text and icon.
class VexumiDropdown<T> extends StatefulWidget {
  const VexumiDropdown({
    required this.value,
    required this.items,
    required this.onChanged,
    this.dropdownKey,
    this.icon,
    this.hint,
    this.style,
    this.selectedItemBuilder,
    this.isExpanded = false,
    this.isDense = false,
    this.outlined = true,
    this.height = 38,
    this.borderRadius = VexumiSpacing.radiusSm + 2,
    this.padding = const EdgeInsets.symmetric(horizontal: 12),
    super.key,
  });

  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final Key? dropdownKey;
  final Widget? icon;
  final Widget? hint;
  final TextStyle? style;
  final DropdownButtonBuilder? selectedItemBuilder;
  final bool isExpanded;
  final bool isDense;
  final bool outlined;
  final double? height;
  final double borderRadius;
  final EdgeInsetsGeometry padding;

  @override
  State<VexumiDropdown<T>> createState() => _VexumiDropdownState<T>();
}

class _VexumiDropdownState<T> extends State<VexumiDropdown<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final enabled = widget.onChanged != null;
    final radius = BorderRadius.circular(widget.borderRadius);
    final baseBg = !widget.outlined
        ? Colors.transparent
        : (enabled ? c.surface : c.disabledBackground);
    final bg = (_hovered && enabled)
        ? Color.alphaBlend(c.hoverOverlay, baseBg)
        : baseBg;
    final borderSide = widget.outlined
        ? BorderSide(color: enabled ? c.border : c.borderSubtle)
        : BorderSide.none;

    final resolvedStyle = widget.style ??
        Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontSize: 12.5,
              color: enabled ? c.textPrimary : c.disabledForeground,
            );

    final dropdown = DropdownButtonHideUnderline(
      child: DropdownButton<T>(
        key: widget.dropdownKey,
        value: widget.value,
        items: widget.items,
        onChanged: widget.onChanged,
        isExpanded: widget.isExpanded,
        isDense: widget.isDense,
        hint: widget.hint,
        selectedItemBuilder: widget.selectedItemBuilder,
        padding: widget.padding,
        borderRadius: radius,
        focusColor: c.focusOverlay,
        dropdownColor: c.surfaceElevated,
        style: resolvedStyle,
        icon: widget.icon ??
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Icon(
                FluentIcons.chevron_down_20_regular,
                size: 16,
                color: enabled ? c.textSecondary : c.disabledForeground,
              ),
            ),
      ),
    );

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(borderRadius: radius, side: borderSide),
        clipBehavior: Clip.antiAlias,
        child: widget.height == null
            ? dropdown
            : SizedBox(height: widget.height, child: dropdown),
      ),
    );
  }
}
