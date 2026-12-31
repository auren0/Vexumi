import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/audio_volume_control.dart';

class ProjectSettingsDialog extends ConsumerStatefulWidget {
  const ProjectSettingsDialog({super.key});

  @override
  ConsumerState<ProjectSettingsDialog> createState() =>
      _ProjectSettingsDialogState();
}

class _ProjectSettingsDialogState extends ConsumerState<ProjectSettingsDialog> {
  late final TextEditingController _nameCtrl;
  late int _width;
  late int _height;
  late FrameRate _fps;

  static const _resPresets = <(String, int, int)>[
    ('16:9 Full HD (1920×1080)', 1920, 1080),
    ('16:9 HD (1280×720)', 1280, 720),
    ('16:9 4K UHD (3840×2160)', 3840, 2160),
    ('9:16 Vertical (1080×1920)', 1080, 1920),
    ('1:1 Square (1080×1080)', 1080, 1080),
    ('4:3 Classic (1440×1080)', 1440, 1080),
  ];

  @override
  void initState() {
    super.initState();
    final proj = ref.read(projectProvider).project;
    _nameCtrl = TextEditingController(text: proj.name);
    _width = proj.width;
    _height = proj.height;
    _fps = proj.fps;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final c = VexumiColors.of(context);

    final matchedPreset = _resPresets
        .where((p) => p.$2 == _width && p.$3 == _height)
        .firstOrNull;

    return AlertDialog(
      title: Row(
        children: [
          Icon(FluentIcons.options_20_regular, color: c.primary, size: 20),
          const SizedBox(width: 10),
          Text(s.projectSettings),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: InputDecoration(
                labelText: s.projectNameLabel,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              initialValue: matchedPreset?.$1 ?? _resPresets.first.$1,
              decoration: InputDecoration(
                labelText: '${s.resolution} / ${s.aspectRatio}',
                border: const OutlineInputBorder(),
              ),
              items: _resPresets
                  .map((p) => DropdownMenuItem(value: p.$1, child: Text(p.$1)))
                  .toList(),
              onChanged: (val) {
                final picked =
                    _resPresets.where((p) => p.$1 == val).firstOrNull;
                if (picked != null) {
                  setState(() {
                    _width = picked.$2;
                    _height = picked.$3;
                  });
                }
              },
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<FrameRate>(
              initialValue: FrameRate.presets.contains(_fps)
                  ? _fps
                  : FrameRate.fps30,
              decoration: InputDecoration(
                labelText: s.frameRate,
                border: const OutlineInputBorder(),
              ),
              items: FrameRate.presets
                  .map((f) => DropdownMenuItem(value: f, child: Text(f.label)))
                  .toList(),
              onChanged: (val) {
                if (val != null) setState(() => _fps = val);
              },
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                icon: const Icon(Icons.volume_up_outlined),
                label: Text(s.masterVolume),
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const _MasterVolumeDialog(),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: c.primary,
            foregroundColor: c.onPrimary,
          ),
          onPressed: () {
            final cleanName = _nameCtrl.text.trim();
            ref.read(projectProvider.notifier).updateProjectSettings(
                  name: cleanName.isEmpty ? 'Untitled Project' : cleanName,
                  width: _width,
                  height: _height,
                  fps: _fps,
                );
            Navigator.of(context).pop();
          },
          icon: const Icon(FluentIcons.save_20_regular, size: 17),
          label: Text(s.saveProject),
        ),
      ],
    );
  }
}

class _MasterVolumeDialog extends ConsumerWidget {
  const _MasterVolumeDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final audio = ref.watch(projectProvider.select(
      (value) => (value.project.masterVolume, value.project.masterMuted),
    ));
    final notifier = ref.read(projectProvider.notifier);
    final s = AppStrings(ref.watch(settingsProvider.select((v) => v.language)));
    return AlertDialog(
      title: Text(s.masterVolume),
      content: SizedBox(
        width: 320,
        child: AudioVolumeControl(
          strings: s,
          label: s.masterVolume,
          volume: audio.$1,
          muted: audio.$2,
          onPreview: (value) =>
              notifier.previewMasterVolume(value, muted: audio.$2),
          onCommit: (value) => notifier.setMasterVolume(value, muted: audio.$2),
          onMute: (muted) => notifier.setMasterVolume(audio.$1, muted: muted),
          onReset: () => notifier.setMasterVolume(1, muted: false),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }
}
