import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/main.dart' show configureVexumiImageCache;
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';

class _SpyEngineController extends EngineController {
  _SpyEngineController() : super(initialWidth: 320, initialHeight: 180);

  int releaseCount = 0;
  final List<(int, int)> previewSizes = [];

  @override
  bool get isNativeReady => false;

  @override
  void setPreviewResolution(int width, int height) {
    previewSizes.add((width, height));
  }

  @override
  void releaseProjectResources() {
    releaseCount++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('configureVexumiImageCache sets bounded size and byte limits', () {
    configureVexumiImageCache();
    final cache = PaintingBinding.instance.imageCache;
    expect(cache.maximumSize, lessThanOrEqualTo(150));
    expect(cache.maximumSizeBytes, lessThanOrEqualTo(48 << 20));
  });

  test('returnToMainMenu and project switch release engine, history, and state across 5 cycles', () async {
    final tempDir = Directory.systemTemp.createTempSync('vexumi_9693_test_');
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: tempDir.path);
    cache.saveSetting('autosave_enabled', 'false');
    cache.saveSetting('ai_disabled', 'true');
    final spyEngine = _SpyEngineController();

    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        engineControllerProvider.overrideWithValue(spyEngine),
      ],
    );

    try {
      final projNotifier = container.read(projectProvider.notifier);
      final pbNotifier = container.read(playbackProvider.notifier);

      for (var cycle = 1; cycle <= 5; cycle++) {
        projNotifier.newProject(
          name: 'Cycle $cycle',
          width: 1920,
          height: 1080,
          fps: const FrameRate(60, 1),
          asDraft: true,
        );
        projNotifier.addTextClip(content: 'Clip A $cycle', startUs: 0);
        projNotifier.addTextClip(content: 'Clip B $cycle', startUs: 1000000);
        pbNotifier.seekUs(500000, immediate: true);

        final openState = container.read(projectProvider);
        expect(openState.isEditorOpen, isTrue);
        expect(openState.project.clips.length, 2);
        expect(openState.canUndo, isTrue);

        final releasesBefore = spyEngine.releaseCount;
        await projNotifier.returnToMainMenu();

        final closedState = container.read(projectProvider);
        final closedPb = container.read(playbackProvider);
        expect(closedState.isEditorOpen, isFalse);
        expect(closedState.project.clips, isEmpty);
        expect(closedState.project.assets, isEmpty);
        expect(closedState.canUndo, isFalse);
        expect(closedState.canRedo, isFalse);
        expect(closedState.isDirty, isFalse);
        expect(closedPb.selectedClipId, isNull);
        expect(pbNotifier.playheadUs.value, 0);
        expect(spyEngine.releaseCount, greaterThan(releasesBefore));
        expect(PaintingBinding.instance.imageCache.currentSize, 0);
      }
    } finally {
      container.dispose();
      cache.dispose();
      tempDir.deleteSync(recursive: true);
    }
  });

  test('changing PreviewQuality syncs 4K preview resolution to native engine', () async {
    final tempDir = Directory.systemTemp.createTempSync('vexumi_9693_q_test_');
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: tempDir.path);
    cache.saveSetting('autosave_enabled', 'false');
    final spyEngine = _SpyEngineController();

    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        engineControllerProvider.overrideWithValue(spyEngine),
      ],
    );

    try {
      final projNotifier = container.read(projectProvider.notifier);
      final settingsNotifier = container.read(settingsProvider.notifier);

      settingsNotifier.setPreviewQuality(PreviewQuality.full);
      projNotifier.newProject(
        name: '4K Test',
        width: 3840,
        height: 2160,
        fps: const FrameRate(60, 1),
        asDraft: true,
      );
      expect(spyEngine.previewSizes.last, (3840, 2160));

      settingsNotifier.setPreviewQuality(PreviewQuality.half);
      expect(spyEngine.previewSizes.last, (1920, 1080));

      settingsNotifier.setPreviewQuality(PreviewQuality.quarter);
      expect(spyEngine.previewSizes.last, (960, 540));
    } finally {
      container.dispose();
      cache.dispose();
      tempDir.deleteSync(recursive: true);
    }
  });

  test('all Image.file thumbnail usages in lib/ bound decode resolution with cacheWidth or cacheHeight', () {
    final libDir = Directory('lib');
    expect(libDir.existsSync(), isTrue);
    final violations = <String>[];
    final pattern = RegExp(r'Image\.file\s*\(');

    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final content = entity.readAsStringSync();
      for (final match in pattern.allMatches(content)) {
        var depth = 1;
        var idx = match.end;
        while (idx < content.length && depth > 0) {
          final ch = content.codeUnitAt(idx);
          if (ch == 0x28 /* ( */) depth++;
          if (ch == 0x29 /* ) */) depth--;
          idx++;
        }
        final call = content.substring(match.start, idx);
        if (!call.contains('cacheWidth') && !call.contains('cacheHeight')) {
          final line = '\n'.allMatches(content.substring(0, match.start)).length + 1;
          violations.add('${entity.path}:$line');
        }
      }
    }
    expect(
      violations,
      isEmpty,
      reason: 'Every Image.file() in lib/ must specify cacheWidth or cacheHeight to prevent decoding full 4K/8K images.',
    );
  });
}
