import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/l10n/app_localizations.dart';

class AudioVolumeControl extends StatefulWidget {
  const AudioVolumeControl({
    super.key,
    required this.strings,
    required this.label,
    required this.volume,
    required this.muted,
    required this.onPreview,
    required this.onCommit,
    required this.onMute,
    this.onReset,
  });

  final AppStrings strings;
  final String label;
  final double volume;
  final bool muted;
  final ValueChanged<double> onPreview;
  final ValueChanged<double> onCommit;
  final ValueChanged<bool> onMute;
  final VoidCallback? onReset;

  @override
  State<AudioVolumeControl> createState() => _AudioVolumeControlState();
}

class _AudioVolumeControlState extends State<AudioVolumeControl> {
  double? _preview;

  @override
  Widget build(BuildContext context) {
    final volume = _preview ?? widget.volume;
    final gain = widget.muted ? 0.0 : volume;
    final decibels = gain == 0
        ? '−∞'
        : (20 * math.log(gain) / math.ln10).toStringAsFixed(1);
    final valueText = '${(volume * 100).round()}% · $decibels dB';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(valueText, textAlign: TextAlign.center),
        Row(
          children: [
            IconButton(
              tooltip: widget.muted
                  ? widget.strings.unmuteAudio
                  : widget.strings.muteAudio,
              icon: Icon(widget.muted ? Icons.volume_off : Icons.volume_up),
              onPressed: () => widget.onMute(!widget.muted),
            ),
            Expanded(
              child: Slider(
                label: valueText,
                semanticFormatterCallback: (value) =>
                    '${widget.label} ${(value * 100).round()}%',
                value: volume,
                divisions: 100,
                onChanged: (value) {
                  setState(() => _preview = value);
                  widget.onPreview(value);
                },
                onChangeEnd: (value) {
                  setState(() => _preview = null);
                  widget.onCommit(value);
                },
              ),
            ),
            if (widget.onReset != null)
              IconButton(
                tooltip: widget.strings.resetVolume,
                icon: const Icon(Icons.restart_alt),
                onPressed: widget.onReset,
              ),
          ],
        ),
      ],
    );
  }
}
