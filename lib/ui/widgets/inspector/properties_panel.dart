import 'dart:math' as math;
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../domain/models/clip.dart';
import '../../../domain/models/effects.dart';
import '../../../state/playback_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/compact_switch_tile.dart';
import '../common/property_slider.dart';

class PropertiesPanel extends ConsumerStatefulWidget {
  const PropertiesPanel({super.key});

  @override
  ConsumerState<PropertiesPanel> createState() => _PropertiesPanelState();
}

class _PropertiesPanelState extends ConsumerState<PropertiesPanel> {
  TimelineClip? _sliderStartSnapshot;
  TextEditingController? _textCtrl;
  String? _boundTextClipId;

  @override
  void dispose() {
    _textCtrl?.dispose();
    super.dispose();
  }

  void _syncTextController(TimelineClip? clip) {
    if (clip?.kind != ClipKind.text || clip?.textData == null) {
      _boundTextClipId = null;
      return;
    }
    if (_boundTextClipId != clip!.id) {
      _textCtrl?.dispose();
      _textCtrl = TextEditingController(text: clip.textData!.content);
      _boundTextClipId = clip.id;
    } else if (_textCtrl != null &&
        _textCtrl!.text != clip.textData!.content) {
      _textCtrl!.text = clip.textData!.content;
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = ref.watch(settingsProvider).language;
    final s = AppStrings(lang);
    final selectedId =
        ref.watch(playbackProvider.select((st) => st.selectedClipId));
    // Values follow a key drag when it ends (see settledState).
    final project = ref
        .watch(projectProvider
            .select(ref.read(projectProvider.notifier).settledState))
        .project;
    final clip = project.clipById(selectedId);
    final notifier = ref.read(projectProvider.notifier);
    final c = VexumiColors.of(context);

    _syncTextController(clip);

    return Material(
      color: c.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.borderSubtle)),
            ),
            child: Row(
              children: [
                Icon(FluentIcons.options_20_regular,
                    size: 16, color: c.textSecondary),
                const SizedBox(width: 8),
                Text(
                  s.inspector,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                    color: c.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: clip == null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(FluentIcons.options_24_regular,
                              size: 32, color: c.textMuted),
                          const SizedBox(height: 10),
                          Text(
                            s.selectClipHint,
                            textAlign: TextAlign.center,
                            style:
                                TextStyle(color: c.textMuted, fontSize: 12.5),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView(
                    padding: const EdgeInsets.all(12),
                    children: [
                      _SectionHeader(title: clip.name),
                      if (clip.kind == ClipKind.text &&
                          clip.textData != null) ...[
                        const SizedBox(height: 10),
                        _SectionHeader(title: s.textProperties),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _textCtrl,
                          maxLines: 2,
                          decoration: InputDecoration(
                            labelText: s.textContent,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          onChanged: (txt) {
                            notifier.updateClip(
                              clip.copyWith(
                                name: txt.isEmpty ? 'Text' : txt,
                                textData: clip.textData!.copyWith(content: txt),
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 10),
                        DropdownButtonFormField<String>(
                          initialValue: const [
                            'Segoe UI',
                            'Arial',
                            'Consolas',
                            'Georgia',
                            'Impact',
                          ].contains(clip.textData!.fontFamily)
                              ? clip.textData!.fontFamily
                              : 'Segoe UI',
                          decoration: InputDecoration(
                            labelText: s.fontFamily,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          items: const [
                            'Segoe UI',
                            'Arial',
                            'Consolas',
                            'Georgia',
                            'Impact',
                          ]
                              .map((f) =>
                                  DropdownMenuItem(value: f, child: Text(f)))
                              .toList(),
                          onChanged: (f) {
                            if (f != null) {
                              notifier.updateClip(clip.copyWith(
                                  textData:
                                      clip.textData!.copyWith(fontFamily: f)));
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        _SliderRow(
                          label: s.fontSize,
                          value: clip.textData!.fontSize.clamp(16.0, 180.0),
                          min: 16.0,
                          max: 180.0,
                          valueText: '${clip.textData!.fontSize.round()} px',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(
                              textData: clip.textData!.copyWith(fontSize: v),
                            ),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                              textData: base.textData!.copyWith(fontSize: v),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            Text(s.textColor,
                                style: const TextStyle(fontSize: 12)),
                            const Spacer(),
                            for (final argb in const [
                              0xFFFFFFFF,
                              0xFF00C2FF,
                              0xFFFACC15,
                              0xFFEF4444,
                              0xFF10B981,
                            ])
                              GestureDetector(
                                onTap: () => notifier.updateClip(clip.copyWith(
                                    textData: clip.textData!
                                        .copyWith(colorArgb: argb))),
                                child: Container(
                                  width: 22,
                                  height: 22,
                                  margin: const EdgeInsets.only(left: 6),
                                  decoration: BoxDecoration(
                                    color: Color(argb),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: clip.textData!.colorArgb == argb
                                          ? c.primary
                                          : c.border,
                                      width: 2,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SegmentedButton<TextAlignOption>(
                          segments: const [
                            ButtonSegment(
                                value: TextAlignOption.left,
                                icon: Icon(
                                    FluentIcons.text_align_left_20_regular,
                                    size: 16)),
                            ButtonSegment(
                                value: TextAlignOption.center,
                                icon: Icon(
                                    FluentIcons.text_align_center_20_regular,
                                    size: 16)),
                            ButtonSegment(
                                value: TextAlignOption.right,
                                icon: Icon(
                                    FluentIcons.text_align_right_20_regular,
                                    size: 16)),
                          ],
                          selected: {clip.textData!.align},
                          onSelectionChanged: (sel) => notifier.updateClip(
                            clip.copyWith(
                              textData:
                                  clip.textData!.copyWith(align: sel.first),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        CompactSwitchTile(
                          title: s.shadow,
                          value: clip.textData!.shadowEnabled,
                          onChanged: (on) => notifier.updateClip(
                            clip.copyWith(
                              textData:
                                  clip.textData!.copyWith(shadowEnabled: on),
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        CompactSwitchTile(
                          title: s.isRu ? 'Обводка (контур)' : 'Stroke Outline',
                          value: clip.textData!.strokeEnabled,
                          onChanged: (on) => notifier.updateClip(
                            clip.copyWith(
                              textData:
                                  clip.textData!.copyWith(strokeEnabled: on),
                            ),
                          ),
                        ),
                        if (clip.textData!.strokeEnabled) ...[
                          const SizedBox(height: 6),
                          _SliderRow(
                            label: s.isRu ? 'Толщина обводки' : 'Stroke Width',
                            value: clip.textData!.strokeWidth.clamp(0.5, 10.0),
                            min: 0.5,
                            max: 10.0,
                            valueText:
                                '${clip.textData!.strokeWidth.toStringAsFixed(1)} px',
                            onStart: () => _sliderStartSnapshot = clip,
                            onChange: (v) => notifier.previewClipTransient(
                              clip.copyWith(
                                textData:
                                    clip.textData!.copyWith(strokeWidth: v),
                              ),
                            ),
                            onEnd: (v) => _commitSlider(
                              notifier,
                              (base) => base.copyWith(
                                textData:
                                    base.textData!.copyWith(strokeWidth: v),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        DropdownButtonFormField<TextAnimationPreset>(
                          initialValue: clip.textData!.animation,
                          decoration: InputDecoration(
                            labelText:
                                s.isRu ? 'Анимация текста' : 'Text Animation',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          items: [
                            DropdownMenuItem(
                              value: TextAnimationPreset.none,
                              child: Text(s.isRu ? 'Без анимации' : 'None'),
                            ),
                            DropdownMenuItem(
                              value: TextAnimationPreset.fadeIn,
                              child: Text(
                                  s.isRu ? 'Плавное появление' : 'Fade In'),
                            ),
                            DropdownMenuItem(
                              value: TextAnimationPreset.popUp,
                              child:
                                  Text(s.isRu ? 'Импульс (Pop-up)' : 'Pop Up'),
                            ),
                            DropdownMenuItem(
                              value: TextAnimationPreset.slideUp,
                              child:
                                  Text(s.isRu ? 'Подъём снизу' : 'Slide Up'),
                            ),
                            DropdownMenuItem(
                              value: TextAnimationPreset.wordHighlight,
                              child: Text(s.isRu
                                  ? 'Подсветка слов (Караоке)'
                                  : 'Word Highlight'),
                            ),
                          ],
                          onChanged: (anim) {
                            if (anim != null) {
                              notifier.updateClip(
                                clip.copyWith(
                                  textData:
                                      clip.textData!.copyWith(animation: anim),
                                ),
                              );
                            }
                          },
                        ),
                      ],
                      if (clip.kind == ClipKind.video ||
                          clip.kind == ClipKind.audio)
                        _SliderRow(
                          label: s.speed,
                          value: clip.speed,
                          min: 0.25,
                          max: 4.0,
                          valueText: '${clip.speed.toStringAsFixed(2)}x',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) {
                            notifier.previewClipTransient(
                              notifier.applyClipSpeedChange(clip, v),
                            );
                          },
                          onEnd: (v) {
                            if (_sliderStartSnapshot != null) {
                              notifier.commitClipUpdate(
                                _sliderStartSnapshot!,
                                notifier.applyClipSpeedChange(
                                  _sliderStartSnapshot!,
                                  v,
                                ),
                                description: 'Change speed',
                              );
                            }
                            _sliderStartSnapshot = null;
                          },
                        ),
                      if (clip.kind != ClipKind.audio) ...[
                        const SizedBox(height: 10),
                        _SectionHeader(
                          title: s.transform,
                          onReset: () => notifier.updateClip(
                            clip.copyWith(transform: const ClipTransform()),
                            description: 'Reset transform',
                          ),
                        ),
                        ValueListenableBuilder<int>(
                          valueListenable:
                              ref.read(playbackProvider.notifier).playheadUs,
                          builder: (ctx, playheadUs, _) {
                            final localUs = notifier.clipLocalOffsetAtPlayheadUs(
                              clip,
                              atTimelineUs: playheadUs,
                            );
                            final evalTr = clip.transform.evaluateAt(localUs);
                            final tolUs = notifier.keyframeMatchToleranceUs;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _KeyframedSliderRow(
                                  label: s.positionX,
                                  param: TransformParam.posX,
                                  track: clip.transform.posXTrack,
                                  localOffsetUs: localUs,
                                  toleranceUs: tolUs,
                                  value: evalTr.posX.clamp(-1.0, 1.0),
                                  min: -1.0,
                                  max: 1.0,
                                  valueText: evalTr.posX.toStringAsFixed(2),
                                  isRu: s.isRu,
                                  onStart: () => _sliderStartSnapshot = clip,
                                  onChange: (v) =>
                                      notifier.previewClipTransient(
                                    notifier.applyTransformValueAtPlayhead(
                                      clip,
                                      TransformParam.posX,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onEnd: (v) => _commitSlider(
                                    notifier,
                                    (base) =>
                                        notifier.applyTransformValueAtPlayhead(
                                      base,
                                      TransformParam.posX,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onToggleAnimation: () =>
                                      notifier.toggleParamAnimationEnabled(
                                    clip.id,
                                    TransformParam.posX,
                                  ),
                                  onToggleKeyframe: () =>
                                      notifier.toggleKeyframeAtPlayhead(
                                    clip.id,
                                    TransformParam.posX,
                                  ),
                                  onPrevKeyframe: () =>
                                      notifier.seekToPreviousKeyframe(
                                    clip.id,
                                    param: TransformParam.posX,
                                  ),
                                  onNextKeyframe: () =>
                                      notifier.seekToNextKeyframe(
                                    clip.id,
                                    param: TransformParam.posX,
                                  ),
                                  onSelectInterpolation: (interp) =>
                                      notifier.setKeyframeInterpolation(
                                    clip.id,
                                    TransformParam.posX,
                                    interp,
                                    offsetUs: localUs,
                                  ),
                                ),
                                _KeyframedSliderRow(
                                  label: s.positionY,
                                  param: TransformParam.posY,
                                  track: clip.transform.posYTrack,
                                  localOffsetUs: localUs,
                                  toleranceUs: tolUs,
                                  value: evalTr.posY.clamp(-1.0, 1.0),
                                  min: -1.0,
                                  max: 1.0,
                                  valueText: evalTr.posY.toStringAsFixed(2),
                                  isRu: s.isRu,
                                  onStart: () => _sliderStartSnapshot = clip,
                                  onChange: (v) =>
                                      notifier.previewClipTransient(
                                    notifier.applyTransformValueAtPlayhead(
                                      clip,
                                      TransformParam.posY,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onEnd: (v) => _commitSlider(
                                    notifier,
                                    (base) =>
                                        notifier.applyTransformValueAtPlayhead(
                                      base,
                                      TransformParam.posY,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onToggleAnimation: () =>
                                      notifier.toggleParamAnimationEnabled(
                                    clip.id,
                                    TransformParam.posY,
                                  ),
                                  onToggleKeyframe: () =>
                                      notifier.toggleKeyframeAtPlayhead(
                                    clip.id,
                                    TransformParam.posY,
                                  ),
                                  onPrevKeyframe: () =>
                                      notifier.seekToPreviousKeyframe(
                                    clip.id,
                                    param: TransformParam.posY,
                                  ),
                                  onNextKeyframe: () =>
                                      notifier.seekToNextKeyframe(
                                    clip.id,
                                    param: TransformParam.posY,
                                  ),
                                  onSelectInterpolation: (interp) =>
                                      notifier.setKeyframeInterpolation(
                                    clip.id,
                                    TransformParam.posY,
                                    interp,
                                    offsetUs: localUs,
                                  ),
                                ),
                                _KeyframedSliderRow(
                                  label: s.scale,
                                  param: TransformParam.scale,
                                  track: clip.transform.scaleXTrack,
                                  localOffsetUs: localUs,
                                  toleranceUs: tolUs,
                                  value: evalTr.scaleX.clamp(0.1, 3.0),
                                  min: 0.1,
                                  max: 3.0,
                                  valueText:
                                      '${(evalTr.scaleX * 100).round()}%',
                                  isRu: s.isRu,
                                  onStart: () => _sliderStartSnapshot = clip,
                                  onChange: (v) =>
                                      notifier.previewClipTransient(
                                    notifier.applyTransformValueAtPlayhead(
                                      clip,
                                      TransformParam.scale,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onEnd: (v) => _commitSlider(
                                    notifier,
                                    (base) =>
                                        notifier.applyTransformValueAtPlayhead(
                                      base,
                                      TransformParam.scale,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onToggleAnimation: () =>
                                      notifier.toggleParamAnimationEnabled(
                                    clip.id,
                                    TransformParam.scale,
                                  ),
                                  onToggleKeyframe: () =>
                                      notifier.toggleKeyframeAtPlayhead(
                                    clip.id,
                                    TransformParam.scale,
                                  ),
                                  onPrevKeyframe: () =>
                                      notifier.seekToPreviousKeyframe(
                                    clip.id,
                                    param: TransformParam.scale,
                                  ),
                                  onNextKeyframe: () =>
                                      notifier.seekToNextKeyframe(
                                    clip.id,
                                    param: TransformParam.scale,
                                  ),
                                  onSelectInterpolation: (interp) =>
                                      notifier.setKeyframeInterpolation(
                                    clip.id,
                                    TransformParam.scale,
                                    interp,
                                    offsetUs: localUs,
                                  ),
                                ),
                                _KeyframedSliderRow(
                                  label: s.rotation,
                                  param: TransformParam.rotationDeg,
                                  track: clip.transform.rotationTrack,
                                  localOffsetUs: localUs,
                                  toleranceUs: tolUs,
                                  value:
                                      evalTr.rotationDeg.clamp(-180.0, 180.0),
                                  min: -180.0,
                                  max: 180.0,
                                  valueText: '${evalTr.rotationDeg.round()}°',
                                  isRu: s.isRu,
                                  onStart: () => _sliderStartSnapshot = clip,
                                  onChange: (v) =>
                                      notifier.previewClipTransient(
                                    notifier.applyTransformValueAtPlayhead(
                                      clip,
                                      TransformParam.rotationDeg,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onEnd: (v) => _commitSlider(
                                    notifier,
                                    (base) =>
                                        notifier.applyTransformValueAtPlayhead(
                                      base,
                                      TransformParam.rotationDeg,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onToggleAnimation: () =>
                                      notifier.toggleParamAnimationEnabled(
                                    clip.id,
                                    TransformParam.rotationDeg,
                                  ),
                                  onToggleKeyframe: () =>
                                      notifier.toggleKeyframeAtPlayhead(
                                    clip.id,
                                    TransformParam.rotationDeg,
                                  ),
                                  onPrevKeyframe: () =>
                                      notifier.seekToPreviousKeyframe(
                                    clip.id,
                                    param: TransformParam.rotationDeg,
                                  ),
                                  onNextKeyframe: () =>
                                      notifier.seekToNextKeyframe(
                                    clip.id,
                                    param: TransformParam.rotationDeg,
                                  ),
                                  onSelectInterpolation: (interp) =>
                                      notifier.setKeyframeInterpolation(
                                    clip.id,
                                    TransformParam.rotationDeg,
                                    interp,
                                    offsetUs: localUs,
                                  ),
                                ),
                                _SectionHeader(title: s.opacity),
                                _KeyframedSliderRow(
                                  label: s.opacity,
                                  param: TransformParam.opacity,
                                  track: clip.transform.opacityTrack,
                                  localOffsetUs: localUs,
                                  toleranceUs: tolUs,
                                  value: evalTr.opacity.clamp(0.0, 1.0),
                                  min: 0.0,
                                  max: 1.0,
                                  valueText:
                                      '${(evalTr.opacity * 100).round()}%',
                                  isRu: s.isRu,
                                  onStart: () => _sliderStartSnapshot = clip,
                                  onChange: (v) =>
                                      notifier.previewClipTransient(
                                    notifier.applyTransformValueAtPlayhead(
                                      clip,
                                      TransformParam.opacity,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onEnd: (v) => _commitSlider(
                                    notifier,
                                    (base) =>
                                        notifier.applyTransformValueAtPlayhead(
                                      base,
                                      TransformParam.opacity,
                                      v,
                                      atLocalOffsetUs: localUs,
                                    ),
                                  ),
                                  onToggleAnimation: () =>
                                      notifier.toggleParamAnimationEnabled(
                                    clip.id,
                                    TransformParam.opacity,
                                  ),
                                  onToggleKeyframe: () =>
                                      notifier.toggleKeyframeAtPlayhead(
                                    clip.id,
                                    TransformParam.opacity,
                                  ),
                                  onPrevKeyframe: () =>
                                      notifier.seekToPreviousKeyframe(
                                    clip.id,
                                    param: TransformParam.opacity,
                                  ),
                                  onNextKeyframe: () =>
                                      notifier.seekToNextKeyframe(
                                    clip.id,
                                    param: TransformParam.opacity,
                                  ),
                                  onSelectInterpolation: (interp) =>
                                      notifier.setKeyframeInterpolation(
                                    clip.id,
                                    TransformParam.opacity,
                                    interp,
                                    offsetUs: localUs,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                        const SizedBox(height: 10),
                        _SectionHeader(
                          title: s.colorAndEffects,
                          onReset: () => notifier.updateClip(
                            clip.copyWith(effects: const ClipEffects()),
                            description: 'Reset effects',
                          ),
                        ),
                        _SliderRow(
                          label: s.brightness,
                          value: clip.effects.brightness.clamp(-0.8, 0.8),
                          min: -0.8,
                          max: 0.8,
                          valueText: clip.effects.brightness.toStringAsFixed(2),
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(
                              effects: clip.effects.copyWith(brightness: v),
                            ),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                              effects: base.effects.copyWith(brightness: v),
                            ),
                          ),
                        ),
                        _SliderRow(
                          label: s.contrast,
                          value: clip.effects.contrast.clamp(0.2, 2.5),
                          min: 0.2,
                          max: 2.5,
                          valueText: clip.effects.contrast.toStringAsFixed(2),
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(
                              effects: clip.effects.copyWith(contrast: v),
                            ),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                              effects: base.effects.copyWith(contrast: v),
                            ),
                          ),
                        ),
                        _SliderRow(
                          label: s.saturation,
                          value: clip.effects.saturation.clamp(0.0, 2.5),
                          min: 0.0,
                          max: 2.5,
                          valueText: clip.effects.saturation.toStringAsFixed(2),
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(
                              effects: clip.effects.copyWith(saturation: v),
                            ),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                              effects: base.effects.copyWith(saturation: v),
                            ),
                          ),
                        ),
                        _SliderRow(
                          label: s.blur,
                          value: clip.effects.blurRadius.clamp(0.0, 25.0),
                          min: 0.0,
                          max: 25.0,
                          valueText: clip.effects.blurRadius.toStringAsFixed(1),
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(
                              effects: clip.effects.copyWith(blurRadius: v),
                            ),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                              effects: base.effects.copyWith(blurRadius: v),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        CompactSwitchTile(
                          title: s.grayscale,
                          value: clip.effects.grayscale > 0.5,
                          onChanged: (on) => notifier.updateClip(
                            clip.copyWith(
                              effects: clip.effects
                                  .copyWith(grayscale: on ? 1.0 : 0.0),
                            ),
                          ),
                        ),
                      ],
                      if (clip.kind == ClipKind.video ||
                          clip.kind == ClipKind.image) ...[
                        const SizedBox(height: 10),
                        _SectionHeader(
                          title: s.crop,
                          onReset: () => notifier.updateClip(
                            clip.copyWith(crop: const ClipCrop()),
                          ),
                        ),
                        _SliderRow(
                          label: s.isRu ? 'Слева' : 'Left',
                          value: clip.crop.left,
                          min: 0.0,
                          max: _cropLimit(clip, clip.crop.right),
                          valueText: '${(clip.crop.left * 100).round()}%',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(crop: clip.crop.copyWith(left: v)),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                                crop: base.crop.copyWith(left: v)),
                          ),
                        ),
                        _SliderRow(
                          label: s.isRu ? 'Справа' : 'Right',
                          value: clip.crop.right,
                          min: 0.0,
                          max: _cropLimit(clip, clip.crop.left),
                          valueText: '${(clip.crop.right * 100).round()}%',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(crop: clip.crop.copyWith(right: v)),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                                crop: base.crop.copyWith(right: v)),
                          ),
                        ),
                        _SliderRow(
                          label: s.isRu ? 'Сверху' : 'Top',
                          value: clip.crop.top,
                          min: 0.0,
                          max: _cropLimit(clip, clip.crop.bottom),
                          valueText: '${(clip.crop.top * 100).round()}%',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(crop: clip.crop.copyWith(top: v)),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) =>
                                base.copyWith(crop: base.crop.copyWith(top: v)),
                          ),
                        ),
                        _SliderRow(
                          label: s.isRu ? 'Снизу' : 'Bottom',
                          value: clip.crop.bottom,
                          min: 0.0,
                          max: _cropLimit(clip, clip.crop.top),
                          valueText: '${(clip.crop.bottom * 100).round()}%',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(crop: clip.crop.copyWith(bottom: v)),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                                crop: base.crop.copyWith(bottom: v)),
                          ),
                        ),
                      ],
                      if (!clip.videoOnly &&
                          (clip.kind == ClipKind.video ||
                           clip.kind == ClipKind.audio)) ...[
                        const SizedBox(height: 10),
                        _SectionHeader(title: s.audio),
                        _SliderRow(
                          label: s.volume,
                          value: clip.volume.clamp(0.0, 2.0),
                          min: 0.0,
                          max: 2.0,
                          valueText: '${(clip.volume * 100).round()}%',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier
                              .previewClipTransient(clip.copyWith(volume: v)),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(volume: v),
                          ),
                        ),
                        _SliderRow(
                          label: s.fadeIn,
                          value: (clip.fadeInUs / 1000000.0).clamp(0.0, 5.0),
                          min: 0.0,
                          max: 5.0,
                          valueText:
                              '${(clip.fadeInUs / 1000000.0).toStringAsFixed(1)}s',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(fadeInUs: (v * 1000000).round()),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                                fadeInUs: (v * 1000000).round()),
                          ),
                        ),
                        _SliderRow(
                          label: s.fadeOut,
                          value: (clip.fadeOutUs / 1000000.0).clamp(0.0, 5.0),
                          min: 0.0,
                          max: 5.0,
                          valueText:
                              '${(clip.fadeOutUs / 1000000.0).toStringAsFixed(1)}s',
                          onStart: () => _sliderStartSnapshot = clip,
                          onChange: (v) => notifier.previewClipTransient(
                            clip.copyWith(fadeOutUs: (v * 1000000).round()),
                          ),
                          onEnd: (v) => _commitSlider(
                            notifier,
                            (base) => base.copyWith(
                                fadeOutUs: (v * 1000000).round()),
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  void _commitSlider(
    ProjectNotifier notifier,
    TimelineClip Function(TimelineClip base) transform,
  ) {
    final base = _sliderStartSnapshot;
    if (base != null) {
      notifier.commitClipUpdate(base, transform(base));
    }
    _sliderStartSnapshot = null;
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.onReset});

  final String title;
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 5, bottom: 4),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              if (onReset != null)
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  hoverColor: c.hoverOverlay,
                  highlightColor: c.pressedOverlay,
                  onTap: onReset,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(FluentIcons.arrow_reset_20_regular,
                        size: 15, color: c.textMuted),
                  ),
                ),
            ],
          ),
          Divider(height: 8, thickness: 1, color: c.borderSubtle),
        ],
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.valueText,
    required this.onStart,
    required this.onChange,
    required this.onEnd,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String valueText;
  final VoidCallback onStart;
  final ValueChanged<double> onChange;
  final ValueChanged<double> onEnd;

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(label,
                  style: TextStyle(fontSize: 11.5, color: c.textPrimary)),
            ),
            const SizedBox(width: 6),
            Text(valueText,
                style: TextStyle(
                    fontSize: 11,
                    fontFamily:
                        Theme.of(context).textTheme.bodyMedium?.fontFamily,
                    color: c.textSecondary)),
          ],
        ),
        PropertySlider(
          slider: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChangeStart: (_) => onStart(),
            onChanged: onChange,
            onChangeEnd: onEnd,
          ),
        ),
      ],
    );
  }
}

class _KeyframedSliderRow extends StatelessWidget {
  const _KeyframedSliderRow({
    required this.label,
    required this.param,
    required this.track,
    required this.localOffsetUs,
    required this.toleranceUs,
    required this.value,
    required this.min,
    required this.max,
    required this.valueText,
    required this.isRu,
    required this.onStart,
    required this.onChange,
    required this.onEnd,
    required this.onToggleAnimation,
    required this.onToggleKeyframe,
    required this.onPrevKeyframe,
    required this.onNextKeyframe,
    required this.onSelectInterpolation,
  });

  final String label;
  final TransformParam param;
  final KeyframeTrack track;
  final int localOffsetUs;
  final int toleranceUs;
  final double value;
  final double min;
  final double max;
  final String valueText;
  final bool isRu;
  final VoidCallback onStart;
  final ValueChanged<double> onChange;
  final ValueChanged<double> onEnd;
  final VoidCallback onToggleAnimation;
  final VoidCallback onToggleKeyframe;
  final VoidCallback onPrevKeyframe;
  final VoidCallback onNextKeyframe;
  final ValueChanged<KeyframeInterpolation> onSelectInterpolation;

  String _interpShortLabel(KeyframeInterpolation i) => switch (i) {
        KeyframeInterpolation.hold => 'Hold',
        KeyframeInterpolation.linear => 'Linear',
        KeyframeInterpolation.easeIn => 'Ease In',
        KeyframeInterpolation.easeOut => 'Ease Out',
        KeyframeInterpolation.easeInOut => 'Ease In/Out',
        KeyframeInterpolation.bezier => 'Bezier',
      };

  @override
  Widget build(BuildContext context) {
    final c = VexumiColors.of(context);
    final activeKf = track.isActive
        ? track.keyframeAt(localOffsetUs, toleranceUs: toleranceUs)
        : null;
    final hasPrev = track.isActive &&
        track.previousKeyframeBefore(localOffsetUs, toleranceUs: toleranceUs) !=
            null;
    final hasNext = track.isActive &&
        track.nextKeyframeAfter(localOffsetUs, toleranceUs: toleranceUs) !=
            null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight:
                      track.isActive ? FontWeight.w600 : FontWeight.w400,
                  color: track.isActive ? c.primary : c.textPrimary,
                ),
              ),
            ),
            Text(
              valueText,
              style: TextStyle(
                fontSize: 11,
                fontFamily:
                    Theme.of(context).textTheme.bodyMedium?.fontFamily,
                color: activeKf != null ? c.warning : c.textSecondary,
                fontWeight:
                    activeKf != null ? FontWeight.w700 : FontWeight.w400,
              ),
            ),
            const SizedBox(width: 4),
            Tooltip(
              message: isRu
                  ? (track.isActive
                      ? 'Отключить анимацию параметра (${track.keyframes.length} кл.)'
                      : 'Включить анимацию параметра')
                  : (track.isActive
                      ? 'Disable parameter animation (${track.keyframes.length} keys)'
                      : 'Enable parameter animation'),
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: onToggleAnimation,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    FluentIcons.timer_20_regular,
                    size: 13.5,
                    color: track.isActive ? c.primary : c.textMuted,
                  ),
                ),
              ),
            ),
            Tooltip(
              message: isRu ? 'Предыдущий ключ' : 'Previous keyframe',
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: hasPrev ? onPrevKeyframe : null,
                child: Padding(
                  padding: const EdgeInsets.all(1.5),
                  child: Icon(
                    FluentIcons.chevron_left_16_regular,
                    size: 13,
                    color: hasPrev
                        ? c.textSecondary
                        : c.textMuted.withValues(alpha: 0.35),
                  ),
                ),
              ),
            ),
            Tooltip(
              message: isRu
                  ? (activeKf != null
                      ? 'Удалить ключевой кадр в позиции плейхеда'
                      : 'Добавить ключевой кадр в позиции плейхеда')
                  : (activeKf != null
                      ? 'Remove keyframe at playhead'
                      : 'Add keyframe at playhead'),
              child: InkWell(
                key: ValueKey('kf_diamond_${param.name}'),
                borderRadius: BorderRadius.circular(4),
                onTap: onToggleKeyframe,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 3.5, vertical: 2.5),
                  child: Transform.rotate(
                    angle: math.pi / 4,
                    child: Container(
                      width: 8.5,
                      height: 8.5,
                      decoration: BoxDecoration(
                        color: activeKf != null
                            ? c.warning
                            : (track.isActive
                                ? c.primary.withValues(alpha: 0.25)
                                : Colors.transparent),
                        border: Border.all(
                          color: activeKf != null
                              ? c.warning
                              : (track.isActive ? c.primary : c.textMuted),
                          width: 1.4,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Tooltip(
              message: isRu ? 'Следующий ключ' : 'Next keyframe',
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: hasNext ? onNextKeyframe : null,
                child: Padding(
                  padding: const EdgeInsets.all(1.5),
                  child: Icon(
                    FluentIcons.chevron_right_16_regular,
                    size: 13,
                    color: hasNext
                        ? c.textSecondary
                        : c.textMuted.withValues(alpha: 0.35),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (activeKf != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Row(
              children: [
                Text(
                  isRu ? 'Кривая ключа:' : 'Curve:',
                  style: TextStyle(fontSize: 10, color: c.textMuted),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Wrap(
                    spacing: 3,
                    runSpacing: 2,
                    children: [
                      // Bezier converts the preset to exact handles, so the
                      // curve does not jump (setKeyframeInterpolation).
                      for (final interp in KeyframeInterpolation.values)
                        InkWell(
                          borderRadius: BorderRadius.circular(4),
                          onTap: () => onSelectInterpolation(interp),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: activeKf.interpolation == interp
                                  ? c.primaryMuted
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(
                                color: activeKf.interpolation == interp
                                    ? c.primary
                                    : c.borderSubtle,
                                width: 1,
                              ),
                            ),
                            child: Text(
                              _interpShortLabel(interp),
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: activeKf.interpolation == interp
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: activeKf.interpolation == interp
                                    ? c.primary
                                    : c.textSecondary,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        PropertySlider(
          slider: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChangeStart: (_) => onStart(),
            onChanged: onChange,
            onChangeEnd: onEnd,
          ),
        ),
      ],
    );
  }
}

double _cropLimit(TimelineClip clip, double opposite) =>
    clip.placement == null ? 0.45 : (0.98 - opposite).clamp(0.0, 0.98);
