import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../core/time/rational_time.dart';
import '../domain/models/project.dart';
import '../native/engine_controller.dart';
import 'app_services_provider.dart';
import 'project_provider.dart';

@immutable
class ExportConfig {
  const ExportConfig({
    required this.outputPath,
    required this.width,
    required this.height,
    required this.fps,
    this.videoBitrateKbps = 8000,
    this.audioBitrateKbps = 192,
    this.preferredEncoder = 'auto',
  });

  final String outputPath;
  final int width;
  final int height;
  final FrameRate fps;
  final int videoBitrateKbps;
  final int audioBitrateKbps;
  final String preferredEncoder;
}

class ExportNotifier extends Notifier<EngineExportProgress> {
  Timer? _pollTimer;

  @override
  EngineExportProgress build() {
    ref.listen(
      projectProvider.select((s) => (s.isEditorOpen, s.project.id)),
      (prev, next) {
        if (prev != null &&
            (!next.$1 || prev.$2 != next.$2) &&
            !state.isRunning) {
          resetStatus();
        }
      },
    );
    ref.onDispose(() {
      _pollTimer?.cancel();
    });
    return const EngineExportProgress();
  }

  bool startExport(ExportConfig config, {VideoProject? projectOverride}) {
    if (state.isRunning) return false;
    final engine = ref.read(engineControllerProvider);
    final project = projectOverride ?? ref.read(projectProvider).project;
    final output = p.normalize(p.absolute(config.outputPath));
    if (project.assets.any((asset) => _sameFile(output, asset.filePath))) {
      state = const EngineExportProgress(
        state: 4,
        errorMessage: 'Choose an output path different from the source media.',
      );
      return false;
    }
    if (!engine.isNativeReady) {
      state = const EngineExportProgress(
        state: 4,
        errorMessage: 'Native video engine is not initialized.',
      );
      return false;
    }

    final timelineMap = jsonDecode(
      project.toEngineTimelineJson(
        overrideWidth: config.width,
        overrideHeight: config.height,
        overrideFps: config.fps,
      ),
    ) as Map<String, dynamic>;

    final specJson = jsonEncode({
      'outputPath': config.outputPath,
      'width': config.width,
      'height': config.height,
      'fpsNum': config.fps.num,
      'fpsDen': config.fps.den,
      'videoBitrateKbps': config.videoBitrateKbps,
      'audioBitrateKbps': config.audioBitrateKbps,
      'preferredEncoder': config.preferredEncoder,
      'timeline': timelineMap,
    });

    final ok = engine.startExport(specJson);
    if (!ok) {
      state = const EngineExportProgress(
        state: 4,
        errorMessage: 'Failed to launch native export job.',
      );
      return false;
    }

    state = const EngineExportProgress(state: 1, progress: 0.0);
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final progress = engine.pollExport();
      state = progress;
      if (progress.state >= 2) {
        _pollTimer?.cancel();
        _pollTimer = null;
        engine.cleanupExportJob();
      }
    });
    return true;
  }

  bool _sameFile(String normalizedOutput, String source) {
    if (source.isEmpty) return false;
    final input = p.normalize(p.absolute(source));
    if (p.equals(normalizedOutput, input)) return true;
    try {
      return FileSystemEntity.identicalSync(input, normalizedOutput) ||
          p.equals(File(input).resolveSymbolicLinksSync(),
              File(normalizedOutput).resolveSymbolicLinksSync());
    } on FileSystemException {
      return false;
    }
  }

  void cancelExport() {
    ref.read(engineControllerProvider).cancelExport();
  }

  void resetStatus() {
    _pollTimer?.cancel();
    _pollTimer = null;
    state = const EngineExportProgress();
  }
}

final exportProvider =
    NotifierProvider<ExportNotifier, EngineExportProgress>(ExportNotifier.new);
