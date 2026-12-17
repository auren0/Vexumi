import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late ProviderContainer container;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_ai_honesty_');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmp.path);
    cache.saveSetting('ai_disabled', 'false');
    engine = EngineController(
      initialWidth: 320,
      initialHeight: 180,
      cacheBudgetMb: 32,
    );
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    engine.dispose();
    cache.dispose();
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('missing ASR produces an explicit notice, never fake phrases', () async {
    final asset = MediaAsset(
      id: 'a1',
      name: 'missing-video.mp4',
      filePath: '${tmp.path}${Platform.pathSeparator}missing-video.mp4',
      type: MediaAssetType.video,
      durationUs: 12000000,
      hasVideo: true,
      hasAudio: true,
    );
    final report = await container
        .read(vexumiAiProvider.notifier)
        .analyzeVideoAsset(asset, language: 'ru', forceRefresh: true);

    expect(report, isNotNull);
    expect(report!.transcript, isEmpty);
    final state = container.read(vexumiAiProvider);
    expect(state.notice, isNotNull);
    expect(
      report.transcript.any(
          (s) => s.text.contains('Всем привет') || s.text.contains('subscribe')),
      isFalse,
    );
  });

  test('subtitle action without a real transcript adds no text clips', () async {
    final project = container.read(projectProvider.notifier);
    project.newProject(name: 'AI honesty');
    final asset = MediaAsset(
      id: 'a1',
      name: 'missing-video.mp4',
      filePath: '${tmp.path}${Platform.pathSeparator}missing-video.mp4',
      type: MediaAssetType.video,
      durationUs: 12000000,
      hasVideo: true,
      hasAudio: true,
    );
    project.applyProjectReplacement(
      container.read(projectProvider).project.copyWith(assets: [asset]),
      label: 'Add test asset',
    );

    final before = container.read(projectProvider).project.clips.length;
    await container
        .read(vexumiAiProvider.notifier)
        .applySubtitlesToCurrentProject(language: 'ru');
    expect(container.read(projectProvider).project.clips.length, before);
    expect(container.read(vexumiAiProvider).notice, isNotNull);
  });
}
