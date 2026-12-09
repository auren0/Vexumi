import 'package:flutter/material.dart';

class PropertySlider extends StatelessWidget {
  const PropertySlider({super.key, required this.slider});

  final Slider slider;

  @override
  Widget build(BuildContext context) {
    // Keep the value-indicator portal and its anchor in the same scroll clip.
    return Semantics(
      container: true,
      child: SizedBox(
        height: 26,
        child: Overlay.wrap(clipBehavior: Clip.none, child: slider),
      ),
    );
  }
}
