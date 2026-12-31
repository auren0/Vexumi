// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/main.dart' show VexumiApp;
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';
import 'package:vexumi/ui/widgets/preview/video_preview_pane.dart';

const String _kScenario =
    String.fromEnvironment('VEXUMI_QA_SCENARIO', defaultValue: 'all');
const String _kVideoPath =
    String.fromEnvironment('VEXUMI_QA_VIDEO', defaultValue: '');
const String _kOutFile =
    String.fromEnvironment('VEXUMI_QA_OUT', defaultValue: '');
const int _kClipCount =
    int.fromEnvironment('VEXUMI_QA_CLIPS', defaultValue: 200);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final tempDir = Directory.systemTemp.createTempSync('vexumi_qa_profile_');
  final cache = SqliteCacheService();
  await cache.init(overrideDirectory: tempDir.path);
  cache.saveSetting('autosave_enabled', 'false');
  cache.saveSetting('ai_disabled', 'true');
  cache.saveSetting('font_family', AppFontFamily.googleSans.name);

  final container = ProviderContainer(
    overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
    ],
  );

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const VexumiApp(),
    ),
  );

  // Let initial shell & engine boot settle before running benchmarks.
  await _delayFrames(20);
  await Future<void>.delayed(const Duration(milliseconds: 500));

  final results = <String, Object?>{
    'scenario': _kScenario,
    'clips': _kClipCount,
    'videoPath': _kVideoPath,
    'timestampUtc': DateTime.now().toUtc().toIso8601String(),
  };

  try {
    await _setupProject(container);
    await _delayFrames(20);
    await Future<void>.delayed(const Duration(milliseconds: 600));

    if (_kScenario == 'drag200' || _kScenario == 'all') {
      results['drag200'] = await _runDrag200(container);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    if (_kScenario == 'theme_ui' || _kScenario == 'all') {
      results['firstSettingsOpen'] = await _runFirstSettingsOpen();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      results['themeSwitchClosed'] = await _runThemeSwitchClosed(container);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      results['themeSwitchSettingsOpen'] =
          await _runThemeSwitchSettingsOpen(container);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      results['playbackUi'] = await _runPlaybackUi(container);
    }

    final encoded = const JsonEncoder.withIndent('  ').convert(results);
    if (_kOutFile.isNotEmpty) {
      File(_kOutFile).writeAsStringSync(encoded);
    }
    stdout.writeln('VEXUMI_QA_JSON_BEGIN');
    stdout.writeln(encoded);
    stdout.writeln('VEXUMI_QA_JSON_END');
  } catch (e, st) {
    stderr.writeln('QA benchmark failed: $e\n$st');
    exitCode = 1;
  } finally {
    container.dispose();
    cache.dispose();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
    // Exit cleanly once benchmark completes.
    exit(exitCode);
  }
}

Future<void> _setupProject(ProviderContainer container) async {
  final proj = container.read(projectProvider.notifier);
  proj.newProject(asDraft: true);
  proj.updateProjectSettings(
    name: 'QA Bench $_kClipCount',
    width: 1920,
    height: 1080,
    fps: const FrameRate(60, 1),
  );

  final videoFile = _kVideoPath.isNotEmpty ? File(_kVideoPath) : null;
  if (videoFile != null && videoFile.existsSync()) {
    const durationUs = 6000000;
    final asset = MediaAsset(
      id: 'qa_video_1',
      name: 'qa_1080p60.mp4',
      filePath: videoFile.path,
      type: MediaAssetType.video,
      durationUs: durationUs,
      width: 1920,
      height: 1080,
      hasAudio: true,
    );
    // Add the same video clip N times sequentially so the timeline has ~200
    // real video clips just like PLAN_9_6_7.md §0.
    const sliceUs = 1000000;
    for (var i = 0; i < _kClipCount; i++) {
      proj.addAssetToTimeline(asset, startUs: i * sliceUs);
    }
  } else {
    for (var i = 0; i < _kClipCount; i++) {
      proj.addTextClip(content: 'Clip $i');
    }
  }

  // Add a text overlay clip at t=0 so we can drag it on the preview canvas.
  proj.addTextClip(content: 'Vexumi QA Title', startUs: 0);
  final selectedId = container.read(playbackProvider).selectedClipId;
  final hero = container.read(projectProvider).project.clipById(selectedId);
  if (hero != null) {
    proj.updateClip(
      hero.copyWith(
        durationUs: 12000000,
        transform: const ClipTransform(posX: 0.15, posY: -0.1),
      ),
    );
  }
  container.read(playbackProvider.notifier).seekUs(200000, immediate: true);
}

Future<Map<String, Object?>> _runDrag200(ProviderContainer container) async {
  final proj = container.read(projectProvider.notifier);
  final engine = container.read(engineControllerProvider);
  final previewRect = _findPreviewRect();
  if (previewRect == null) {
    throw StateError('Could not locate VideoPreviewPane AspectRatio rect');
  }

  final selectedId = container.read(playbackProvider).selectedClipId;
  final initialClip =
      container.read(projectProvider).project.clipById(selectedId);
  final initialPosX = initialClip?.transform.posX ?? 0.0;
  final initialPosY = initialClip?.transform.posY ?? 0.0;

  final collector = _FrameTimingCollector()..start();
  final fullSyncBefore = proj.debugEngineSyncCount;
  final fastPreviewBefore = proj.debugEngineTransformPreviewCount;
  final engBefore = engine.readPlaybackState();

  const pointerId = 71;
  final center = previewRect.center;
  final start = Offset(center.dx + 40, center.dy - 20);

  _dispatchPointer(PointerDownEvent(
    pointer: pointerId,
    position: start,
    kind: PointerDeviceKind.mouse,
    buttons: kPrimaryMouseButton,
  ));

  // Synthetic 250 Hz mouse input (every 4 ms) for 4 seconds = ~1000 events.
  const durationMs = 4000;
  const intervalMs = 4;
  final sw = Stopwatch()..start();
  var prev = start;
  var moveCount = 0;
  while (sw.elapsedMilliseconds < durationMs) {
    final t = sw.elapsedMilliseconds / 1000.0;
    final next = Offset(
      center.dx + math.sin(t * 2.4) * (previewRect.width * 0.25),
      center.dy + math.cos(t * 1.9) * (previewRect.height * 0.22),
    );
    _dispatchPointer(PointerMoveEvent(
      pointer: pointerId,
      position: next,
      delta: next - prev,
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    ));
    prev = next;
    moveCount++;
    await Future<void>.delayed(const Duration(milliseconds: intervalMs));
  }

  final fullSyncDuringDrag = proj.debugEngineSyncCount - fullSyncBefore;
  final fastPreviewDuringDrag =
      proj.debugEngineTransformPreviewCount - fastPreviewBefore;

  _dispatchPointer(PointerUpEvent(
    pointer: pointerId,
    position: prev,
    kind: PointerDeviceKind.mouse,
  ));

  await _delayFrames(6);
  final stats = collector.stop();
  final fullSyncTotal = proj.debugEngineSyncCount - fullSyncBefore;
  final engAfter = engine.readPlaybackState();

  // Verify Undo returns to exact start position in a single step.
  proj.undo();
  await _delayFrames(3);
  final afterUndo =
      container.read(projectProvider).project.clipById(selectedId);
  final undoExact = afterUndo != null &&
      (afterUndo.transform.posX - initialPosX).abs() < 1e-6 &&
      (afterUndo.transform.posY - initialPosY).abs() < 1e-6;

  return {
    'pointerMoves': moveCount,
    'fullJsonSyncsDuringDrag': fullSyncDuringDrag,
    'fullJsonSyncsOnRelease': fullSyncTotal - fullSyncDuringDrag,
    'fastTransformPreviewsDuringDrag': fastPreviewDuringDrag,
    'engineFramesRendered': engAfter.framesRendered - engBefore.framesRendered,
    'engineStaleFramesDropped':
        engAfter.staleFramesDropped - engBefore.staleFramesDropped,
    'undoRestoredExact': undoExact,
    ...stats.toJson(),
  };
}

Future<Map<String, Object?>> _runFirstSettingsOpen() async {
  final nav = _findNavigator();
  final collector = _FrameTimingCollector()..start();
  unawaited(
    nav.push<void>(
      DialogRoute<void>(
        context: nav.context,
        builder: (_) => const SettingsDialog(),
      ),
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 500));
  final stats = collector.stop();
  if (nav.mounted) {
    nav.pop();
  }
  await Future<void>.delayed(const Duration(milliseconds: 250));
  return stats.toJson();
}

Future<Map<String, Object?>> _runThemeSwitchClosed(
    ProviderContainer container) async {
  final settings = container.read(settingsProvider.notifier);
  final collector = _FrameTimingCollector()..start();
  for (final mode in AppThemeMode.values) {
    settings.setThemeMode(mode);
    await Future<void>.delayed(const Duration(milliseconds: 450));
  }
  final stats = collector.stop();
  settings.setThemeMode(AppThemeMode.dark);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  return stats.toJson();
}

Future<Map<String, Object?>> _runThemeSwitchSettingsOpen(
    ProviderContainer container) async {
  final settings = container.read(settingsProvider.notifier);
  final collector = _FrameTimingCollector()..start();

  final modes = AppThemeMode.values;
  var idx = 0;
  for (var round = 0; round < 3; round++) {
    final nav = _findNavigator();
    if (!nav.mounted) break;
    unawaited(
      nav.push<void>(
        DialogRoute<void>(
          context: nav.context,
          builder: (_) => const SettingsDialog(),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    for (var k = 0; k < 2 && idx < modes.length; k++, idx++) {
      settings.setThemeMode(modes[idx]);
      await Future<void>.delayed(const Duration(milliseconds: 450));
    }
    if (nav.mounted) {
      nav.pop();
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }

  final stats = collector.stop();
  settings.setThemeMode(AppThemeMode.dark);
  await Future<void>.delayed(const Duration(milliseconds: 250));
  return stats.toJson();
}

Future<Map<String, Object?>> _runPlaybackUi(
    ProviderContainer container) async {
  final playback = container.read(playbackProvider.notifier);
  playback.seekUs(0, immediate: true);
  await _delayFrames(6);

  double? minPlayBtnX;
  double? maxPlayBtnX;
  var samples = 0;

  void sampleButton() {
    final rect = _findPlayPauseButtonRect();
    if (rect == null) return;
    minPlayBtnX =
        minPlayBtnX == null ? rect.left : math.min(minPlayBtnX!, rect.left);
    maxPlayBtnX =
        maxPlayBtnX == null ? rect.left : math.max(maxPlayBtnX!, rect.left);
    samples++;
  }

  final collector = _FrameTimingCollector()..start();
  playback.play();
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 4000) {
    sampleButton();
    await Future<void>.delayed(const Duration(milliseconds: 16));
  }
  playback.pause();
  await _delayFrames(4);
  final stats = collector.stop();

  final shiftPx = (minPlayBtnX != null && maxPlayBtnX != null)
      ? (maxPlayBtnX! - minPlayBtnX!)
      : -1.0;

  return {
    'durationSec': 4.0,
    'uiFps': double.parse((stats.frames / 4.0).toStringAsFixed(1)),
    'playButtonSamples': samples,
    'playButtonMaxShiftPx': double.parse(shiftPx.toStringAsFixed(3)),
    ...stats.toJson(),
  };
}

void _dispatchPointer(PointerEvent event) {
  GestureBinding.instance.handlePointerEvent(event);
}

Rect? _findPreviewRect() {
  Element? previewPane;
  void visit(Element el) {
    if (previewPane != null) return;
    if (el.widget is VideoPreviewPane) {
      previewPane = el;
      return;
    }
    el.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  if (previewPane == null) return null;

  Element? aspect;
  void findAspect(Element el) {
    if (aspect != null) return;
    if (el.widget is AspectRatio) {
      aspect = el;
      return;
    }
    el.visitChildren(findAspect);
  }

  previewPane!.visitChildren(findAspect);
  final ro = aspect?.renderObject;
  if (ro is! RenderBox || !ro.hasSize) return null;
  final topLeft = ro.localToGlobal(Offset.zero);
  return topLeft & ro.size;
}

Rect? _findPlayPauseButtonRect() {
  Element? found;
  void visit(Element el) {
    if (found != null) return;
    final w = el.widget;
    if (w is IconButton && w.tooltip == 'Play / Pause (Space)') {
      found = el;
      return;
    }
    el.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  final ro = found?.renderObject;
  if (ro is! RenderBox || !ro.hasSize) return null;
  return ro.localToGlobal(Offset.zero) & ro.size;
}

NavigatorState _findNavigator() {
  NavigatorState? nav;
  void visit(Element el) {
    if (nav != null) return;
    if (el is StatefulElement && el.state is NavigatorState) {
      nav = el.state as NavigatorState;
      return;
    }
    el.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  if (nav == null) {
    throw StateError('NavigatorState not found in widget tree');
  }
  return nav!;
}

Future<void> _delayFrames(int count) async {
  for (var i = 0; i < count; i++) {
    final c = Completer<void>();
    SchedulerBinding.instance.addPostFrameCallback((_) => c.complete());
    SchedulerBinding.instance.ensureVisualUpdate();
    await c.future;
  }
}

class _FrameStats {
  const _FrameStats({
    required this.frames,
    required this.buildP50Ms,
    required this.buildP95Ms,
    required this.buildMaxMs,
    required this.rasterP50Ms,
    required this.rasterP95Ms,
    required this.rasterMaxMs,
    required this.totalP50Ms,
    required this.totalP95Ms,
    required this.totalMaxMs,
    required this.over16_7MsCount,
    required this.slowestFrames,
  });

  final int frames;
  final double buildP50Ms;
  final double buildP95Ms;
  final double buildMaxMs;
  final double rasterP50Ms;
  final double rasterP95Ms;
  final double rasterMaxMs;
  final double totalP50Ms;
  final double totalP95Ms;
  final double totalMaxMs;
  final int over16_7MsCount;
  final List<String> slowestFrames;

  Map<String, Object?> toJson() => {
        'frames': frames,
        'buildP50Ms': _r(buildP50Ms),
        'buildP95Ms': _r(buildP95Ms),
        'buildMaxMs': _r(buildMaxMs),
        'rasterP50Ms': _r(rasterP50Ms),
        'rasterP95Ms': _r(rasterP95Ms),
        'rasterMaxMs': _r(rasterMaxMs),
        'buildPlusRasterP50Ms': _r(totalP50Ms),
        'buildPlusRasterP95Ms': _r(totalP95Ms),
        'buildPlusRasterMaxMs': _r(totalMaxMs),
        'framesOver16_7Ms': over16_7MsCount,
        'slowest5': slowestFrames,
      };

  static double _r(double v) => double.parse(v.toStringAsFixed(2));
}

class _FrameTimingCollector {
  final List<double> _buildMs = <double>[];
  final List<double> _rasterMs = <double>[];
  final List<double> _totalMs = <double>[];
  int _over16_7 = 0;
  bool _active = false;

  void start() {
    _buildMs.clear();
    _rasterMs.clear();
    _totalMs.clear();
    _over16_7 = 0;
    _active = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  _FrameStats stop() {
    if (_active) {
      _active = false;
      SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    }
    final indexed = List<int>.generate(_totalMs.length, (i) => i)
      ..sort((a, b) => _totalMs[b].compareTo(_totalMs[a]));
    final slowest = [
      for (final i in indexed.take(5))
        '#$i: b=${_buildMs[i].toStringAsFixed(1)} r=${_rasterMs[i].toStringAsFixed(1)} sum=${_totalMs[i].toStringAsFixed(1)}',
    ];
    return _FrameStats(
      frames: _buildMs.length,
      buildP50Ms: _percentile(_buildMs, 0.50),
      buildP95Ms: _percentile(_buildMs, 0.95),
      buildMaxMs: _max(_buildMs),
      rasterP50Ms: _percentile(_rasterMs, 0.50),
      rasterP95Ms: _percentile(_rasterMs, 0.95),
      rasterMaxMs: _max(_rasterMs),
      totalP50Ms: _percentile(_totalMs, 0.50),
      totalP95Ms: _percentile(_totalMs, 0.95),
      totalMaxMs: _max(_totalMs),
      over16_7MsCount: _over16_7,
      slowestFrames: slowest,
    );
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_active) return;
    for (final t in timings) {
      final b = t.buildDuration.inMicroseconds / 1000.0;
      final r = t.rasterDuration.inMicroseconds / 1000.0;
      final sum = b + r;
      _buildMs.add(b);
      _rasterMs.add(r);
      _totalMs.add(sum);
      if (b > 16.7 || r > 16.7) {
        _over16_7++;
      }
    }
  }

  static double _percentile(List<double> values, double q) {
    if (values.isEmpty) return 0;
    final sorted = List<double>.from(values)..sort();
    final idx = ((sorted.length - 1) * q).ceil().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  static double _max(List<double> values) {
    if (values.isEmpty) return 0;
    var m = values.first;
    for (final v in values) {
      if (v > m) m = v;
    }
    return m;
  }
}
