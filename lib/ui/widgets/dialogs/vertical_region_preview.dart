import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/vexumi_theme.dart';
import '../../../domain/models/vertical_video.dart';

class VerticalRegionPreview extends StatelessWidget {
  const VerticalRegionPreview({
    super.key,
    required this.title,
    required this.frameSize,
    required this.frame,
    required this.main,
    required this.webcam,
    required this.editWebcam,
    required this.lockAspect,
    required this.onStart,
    required this.onChanged,
    required this.onEnd,
    required this.onCancel,
    this.safeZones = false,
    this.showRegions = true,
  });

  final String title;
  final Size frameSize;
  final Widget frame;
  final Rect main;
  final Rect? webcam;
  final bool editWebcam;
  final bool lockAspect;
  final bool safeZones;
  final bool showRegions;
  final VoidCallback onStart;
  final ValueChanged<Rect> onChanged;
  final VoidCallback onEnd;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = VexumiColors.of(context);
    final regions = <(Rect, Color, bool)>[
      (main, Colors.blueAccent, !editWebcam),
      if (webcam case final rect?) (rect, Colors.purpleAccent, editWebcam),
    ]..sort((a, b) => (a.$3 ? 1 : 0) - (b.$3 ? 1 : 0));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 6),
        SizedBox(
          height: 270,
          child: ColoredBox(
            color: colors.surfaceElevated,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final fitted = videoFrameRect(constraints.biggest, frameSize);
                return Stack(
                  children: [
                    Positioned.fromRect(
                      rect: fitted,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned.fill(child: frame),
                          if (safeZones)
                            Positioned.fromRect(
                              rect: Rect.fromLTRB(
                                fitted.width * 0.07,
                                fitted.height * 0.12,
                                fitted.width * 0.86,
                                fitted.height * 0.78,
                              ),
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                      color: Colors.white70,
                                      width: 1.5,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          for (final (rect, color, active)
                              in showRegions
                                  ? regions
                                  : const <(Rect, Color, bool)>[])
                            _RegionFrame(
                              key: ValueKey(color),
                              rect: rect,
                              size: fitted.size,
                              color: color,
                              active: active,
                              lockAspect: lockAspect,
                              onStart: onStart,
                              onChanged: onChanged,
                              onEnd: onEnd,
                              onCancel: onCancel,
                            ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _RegionFrame extends StatefulWidget {
  const _RegionFrame({
    super.key,
    required this.rect,
    required this.size,
    required this.color,
    required this.active,
    required this.lockAspect,
    required this.onStart,
    required this.onChanged,
    required this.onEnd,
    required this.onCancel,
  });

  final Rect rect;
  final Size size;
  final Color color;
  final bool active;
  final bool lockAspect;
  final VoidCallback onStart;
  final ValueChanged<Rect> onChanged;
  final VoidCallback onEnd;
  final VoidCallback onCancel;

  @override
  State<_RegionFrame> createState() => _RegionFrameState();
}

class _RegionFrameState extends State<_RegionFrame> {
  late Rect _start;
  late Offset _pointerStart;
  late Size _originalSize;
  static const _handles = [
    (-1, -1),
    (0, -1),
    (1, -1),
    (-1, 0),
    (1, 0),
    (-1, 1),
    (0, 1),
    (1, 1),
  ];

  Widget _dragTarget({
    required Widget child,
    required MouseCursor cursor,
    int x = 0,
    int y = 0,
  }) => MouseRegion(
    cursor: cursor,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      dragStartBehavior: DragStartBehavior.down,
      onPanStart: (details) {
        _start = widget.rect;
        _pointerStart = details.globalPosition;
        _originalSize = widget.size;
        widget.onStart();
      },
      onPanUpdate: (details) {
        final delta = details.globalPosition - _pointerStart;
        widget.onChanged(
          dragVideoRegion(
            _start,
            Offset(
              delta.dx / _originalSize.width,
              delta.dy / _originalSize.height,
            ),
            horizontal: x,
            vertical: y,
            lockAspect: widget.lockAspect,
          ),
        );
      },
      onPanEnd: (_) => widget.onEnd(),
      onPanCancel: widget.onCancel,
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final rect = Rect.fromLTRB(
      widget.rect.left * widget.size.width,
      widget.rect.top * widget.size.height,
      widget.rect.right * widget.size.width,
      widget.rect.bottom * widget.size.height,
    );
    final border = DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: widget.color, width: 2),
      ),
    );
    return Positioned.fromRect(
      rect: rect,
      child: IgnorePointer(
        ignoring: !widget.active,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: widget.active
                  ? _dragTarget(cursor: SystemMouseCursors.move, child: border)
                  : border,
            ),
            if (widget.active)
              for (final (x, y) in _handles)
                Positioned(
                  left: rect.width * (x + 1) / 2 - 7,
                  top: rect.height * (y + 1) / 2 - 7,
                  width: 14,
                  height: 14,
                  child: _dragTarget(
                    x: x,
                    y: y,
                    cursor: x == 0
                        ? SystemMouseCursors.resizeUpDown
                        : y == 0
                        ? SystemMouseCursors.resizeLeftRight
                        : x == y
                        ? SystemMouseCursors.resizeUpLeftDownRight
                        : SystemMouseCursors.resizeUpRightDownLeft,
                    child: Center(
                      child: SizedBox.square(
                        dimension: 7,
                        child: ColoredBox(color: widget.color),
                      ),
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}
