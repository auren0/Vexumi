import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../core/time/rational_time.dart';
import '../../../domain/models/project.dart';
import '../../../state/export_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import '../common/vexumi_controls.dart';

class PublishExportSelection {
  const PublishExportSelection(this.path);
  final String path;
}

class ExportDialog extends ConsumerStatefulWidget {
  const ExportDialog({super.key, this.project, this.offerPublish = false});

  final bool offerPublish;

  final VideoProject? project;

  @override
  ConsumerState<ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends ConsumerState<ExportDialog> {
  late int _width;
  late int _height;
  late FrameRate _fps;
  int _bitrateKbps = 8000;
  late final TextEditingController _pathCtrl;
  String? _jobOutputPath;

  static const _resOptions = <(String, int, int)>[
    ('1920×1080 (Full HD)', 1920, 1080),
    ('1280×720 (HD)', 1280, 720),
    ('3840×2160 (4K UHD)', 3840, 2160),
    ('1080×1920 (Vertical 9:16)', 1080, 1920),
    ('720×1280 (Vertical 9:16)', 720, 1280),
    ('1080×1080 (Square 1:1)', 1080, 1080),
    ('1080×1350 (Portrait 4:5)', 1080, 1350),
  ];

  @override
  void initState() {
    super.initState();
    final proj = widget.project ?? ref.read(projectProvider).project;
    _width = proj.width;
    _height = proj.height;
    _fps = proj.fps;
    final safeName = proj.name.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
    final defaultName = '${safeName.isEmpty ? 'vexumi_export' : safeName}.mp4';
    final profile = Platform.environment['USERPROFILE'];
    final videos = profile == null ? null : p.join(profile, 'Videos');
    final baseDir = proj.filePath != null
        ? p.dirname(proj.filePath!)
        : videos != null && Directory(videos).existsSync()
            ? videos
            : (profile ?? Directory.current.path);
    _pathCtrl = TextEditingController(
      text: baseDir.isEmpty ? defaultName : p.join(baseDir, defaultName),
    );
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickSavePath() async {
    final location = await getSaveLocation(
      suggestedName: p.basename(_pathCtrl.text),
      acceptedTypeGroups: const [
        XTypeGroup(label: 'MP4 Video', extensions: ['mp4']),
      ],
    );
    if (location != null && mounted) {
      var chosen = location.path;
      if (!chosen.toLowerCase().endsWith('.mp4')) {
        chosen = '$chosen.mp4';
      }
      setState(() => _pathCtrl.text = chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final exportState = ref.watch(exportProvider);
    final hasClips = (widget.project ?? ref.watch(projectProvider).project)
        .clips.isNotEmpty;
    final c = VexumiColors.of(context);

    final matchedRes =
        _resOptions.where((r) => r.$2 == _width && r.$3 == _height).firstOrNull;

    return AlertDialog(
      title: Row(
        children: [
          Icon(FluentIcons.arrow_export_up_20_regular,
              color: c.primary, size: 20),
          const SizedBox(width: 10),
          Text(s.exportTitle),
        ],
      ),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pathCtrl,
                    enabled: !exportState.isRunning,
                    decoration: InputDecoration(
                      labelText: s.outputPath,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: exportState.isRunning ? null : _pickSavePath,
                  icon: const Icon(FluentIcons.folder_open_20_regular, size: 17),
                  label: Text(s.chooseFile),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: matchedRes?.$1 ?? '$_width × $_height',
                    decoration: InputDecoration(
                      labelText: s.resolution,
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      if (matchedRes == null)
                        DropdownMenuItem(
                          value: '$_width × $_height',
                          child: Text('$_width × $_height'),
                        ),
                      ..._resOptions.map((r) => DropdownMenuItem(
                              value: r.$1,
                              child: Text(
                                r.$1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            )),
                    ],
                    onChanged: exportState.isRunning || widget.project != null
                        ? null
                        : (v) {
                            final picked = _resOptions
                                .where((r) => r.$1 == v)
                                .firstOrNull;
                            if (picked != null) {
                              setState(() {
                                _width = picked.$2;
                                _height = picked.$3;
                              });
                            }
                          },
                  ),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 150,
                  child: DropdownButtonFormField<FrameRate>(
                    isExpanded: true,
                    initialValue: _fps,
                    decoration: InputDecoration(
                      labelText: s.frameRate,
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      if (!FrameRate.presets.contains(_fps))
                        DropdownMenuItem(value: _fps, child: Text(_fps.label)),
                      ...FrameRate.presets.map((f) => DropdownMenuItem(
                              value: f,
                              child: Text(
                                f.label,
                                overflow: TextOverflow.ellipsis,
                              ),
                            )),
                    ],
                    onChanged: exportState.isRunning || widget.project != null
                        ? null
                        : (v) {
                            if (v != null) setState(() => _fps = v);
                          },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text('${s.bitrate}: $_bitrateKbps kbps',
                    style: const TextStyle(fontSize: 12)),
                const SizedBox(width: 12),
                Expanded(
                  child: VexumiDropdown<int>(
                    isExpanded: true,
                    value: _bitrateKbps,
                    items: [
                      for (var bitrate = 1000; bitrate <= 35000; bitrate += 1000)
                        DropdownMenuItem(value: bitrate, child: Text('$bitrate kbps')),
                    ],
                    onChanged: exportState.isRunning
                        ? null
                        : (value) {
                            if (value != null) {
                              setState(() => _bitrateKbps = value);
                            }
                          },
                  ),
                ),
              ],
            ),
            if (exportState.state != 0) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LinearProgressIndicator(
                      value: exportState.progress.clamp(0.0, 1.0),
                      backgroundColor: c.surfaceHover,
                      color: exportState.isFailed
                          ? c.danger
                          : (exportState.isCompleted ? c.success : c.primary),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          exportState.isRunning
                              ? '${(exportState.progress * 100).toStringAsFixed(1)}% (${exportState.currentFrame}/${exportState.totalFrames})'
                              : exportState.isCompleted
                                  ? s.exportComplete
                                  : exportState.isCancelled
                                      ? s.exportCancelled
                                      : '${s.exportFailed}: ${exportState.errorMessage}',
                          style: TextStyle(
                            fontSize: 12,
                            color: exportState.isFailed
                                ? c.danger
                                : exportState.isCompleted
                                    ? c.success
                                    : c.textPrimary,
                          ),
                        ),
                        if (exportState.selectedEncoder.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.primaryMuted,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              exportState.selectedEncoder,
                              style: TextStyle(
                                fontSize: 11,
                                color: c.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (widget.offerPublish &&
            exportState.isCompleted &&
            _jobOutputPath != null)
          FilledButton.tonalIcon(
            onPressed: () {
              final path = _jobOutputPath;
              if (path == null) return;
              ref.read(exportProvider.notifier).resetStatus();
              Navigator.of(context).pop(PublishExportSelection(path));
            },
            icon: const Icon(FluentIcons.cloud_arrow_up_20_regular),
            label: Text(s.isRu ? 'Студия публикации' : 'Publish Studio'),
          ),
        if (exportState.isRunning)
          TextButton(
            onPressed: () => ref.read(exportProvider.notifier).cancelExport(),
            child: Text(s.cancel, style: TextStyle(color: c.danger)),
          )
        else
          TextButton(
            onPressed: () {
              ref.read(exportProvider.notifier).resetStatus();
              Navigator.of(context).pop(
                exportState.isCompleted ? _jobOutputPath : null,
              );
            },
            child: Text(s.close),
          ),
        if (!exportState.isRunning)
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: c.primary,
              foregroundColor: c.onPrimary,
            ),
            onPressed: !hasClips || _pathCtrl.text.trim().isEmpty
                ? null
                : () {
                    final output = _pathCtrl.text.trim();
                    final started = ref.read(exportProvider.notifier).startExport(
                          ExportConfig(
                            outputPath: output,
                            width: _width,
                            height: _height,
                            fps: _fps,
                            videoBitrateKbps: _bitrateKbps,
                          ),
                          projectOverride: widget.project,
                        );
                    _jobOutputPath = started ? output : null;
                  },
            icon: const Icon(FluentIcons.play_20_filled, size: 17),
            label: Text(s.startExport),
          ),
      ],
    );
  }
}
