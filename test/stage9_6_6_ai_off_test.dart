import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/main.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';
import 'package:vexumi/ui/widgets/ai/vexumi_ai_panel.dart';
import 'package:vexumi/ui/widgets/dialogs/vertical_video_studio.dart';

class _Repo extends ProjectRepository {
  _Repo(super.cache);

  @override
  Future<void> markSessionActive() async {}

  @override
  Future<void> clearSessionActive() async {}

  @override
  Future<RecoveryCandidate?> checkCrashRecoveryCandidate() async => null;
}

class _Engine extends EngineController {
  _Engine() : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  @override
  bool get isNativeReady => false;
}

/// Anything on screen that offers an AI feature.
final _aiText = find.textContaining(
  RegExp(r'Vexumi AI|AI Clips|ИИ Клипы|with AI|с ИИ|AI Provider|Провайдер ИИ'),
);

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _Engine engine;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-ai-off-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    cache.saveSetting('autosave_enabled', 'false');
    engine = _Engine();
  });

  tearDown(() {
    engine.dispose();
    cache.dispose();
    try {
      directory.deleteSync(recursive: true);
    } on FileSystemException {
      // A file can still be open for a moment on Windows.
    }
  });

  ProviderContainer newContainer() {
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(_Repo(cache)),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('AI is off unless the user chose otherwise', () {
    // A new profile and an old one (other settings, no choice) alike.
    cache.saveSetting('ai_provider', 'openai_compatible');
    final container = newContainer();
    expect(container.read(settingsProvider).aiDisabled, isTrue);

    container.read(settingsProvider.notifier).setAiDisabled(false);
    expect(cache.getSetting('ai_disabled'), 'false');
    expect(newContainer().read(settingsProvider).aiDisabled, isFalse);
  });

  test('no AI request leaves the app while off, and switching off cancels one '
      'in flight', () async {
    // The widget binding of this file replaces HTTP with a stub; this test
    // talks to a real loopback server.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final requests = <String>[];
    final never = Completer<void>();
    final arrived = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri.path);
      if (!arrived.isCompleted) arrived.complete();
      await never.future;
    });
    addTearDown(() => server.close(force: true));
    cache.saveSetting('ai_provider', AiProviderKind.ollamaLocal.storageKey);
    cache.saveSetting('ai_endpoint', 'http://127.0.0.1:${server.port}');
    cache.saveSetting('ai_llm_model', 'test-model');

    final container = newContainer();
    final ai = container.read(vexumiAiProvider.notifier);
    await ai.checkProviderConnection();
    await ai.submitNaturalLanguagePrompt('add subtitles');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(requests, isEmpty);
    expect(container.read(vexumiAiProvider).pendingPlan, isNull);
    expect(container.read(vexumiAiProvider).chatLog, hasLength(0));

    container.read(settingsProvider.notifier).setAiDisabled(false);
    final running = ai.submitNaturalLanguagePrompt('add subtitles');
    await arrived.future.timeout(const Duration(seconds: 5));
    final replies = container.read(vexumiAiProvider).chatLog.length;
    container.read(settingsProvider.notifier).setAiDisabled(true);
    await running.timeout(const Duration(seconds: 5));
    expect(container.read(vexumiAiProvider).chatLog, hasLength(replies));
  });

  test('no analysis, plan execution or clip search while off; earlier results '
      'and subtitles stay', () async {
    final video = File('${directory.path}/stream.mp4')
      ..writeAsBytesSync(const [0, 1, 2]);
    cache.saveAiAnalysisCache(
      filePath: video.path,
      transcriptJson: '[]',
      highlightsJson: '[]',
      scenesJson: '[]',
    );
    final asset = MediaAsset(
      id: 'a',
      name: 'stream.mp4',
      filePath: video.path,
      type: MediaAssetType.video,
      durationUs: 10000000,
      hasVideo: true,
    );
    final container = newContainer();
    final project = container.read(projectProvider.notifier);
    project.newProject(asDraft: true);
    project.addTextClip(content: 'Recognised earlier');
    final before = container.read(projectProvider).project;
    final ai = container.read(vexumiAiProvider.notifier);

    expect(await ai.analyzeVideoAsset(asset), isNull);
    await ai.applySubtitlesToCurrentProject(language: 'en');
    await ai.removeLongPausesFromTimeline();
    await ai.addLicensedBackgroundMusic(
      VexumiAiNotifier.builtInLicensedMusic.first,
    );
    ai.applySmartReframing(
      aspect: TargetAspectPreset.vertical9x16,
      template: ReframeLayoutTemplate.autoTrackSubject,
    );
    final proposals = await container
        .read(platformIntegrationsProvider.notifier)
        .generateClipsFromStream(
          vod: TwitchVodItem(
            id: 'v',
            title: 'Stream',
            createdAt: DateTime(2026),
            durationUs: 10000000,
            viewCount: 0,
            localFilePath: video.path,
          ),
          config: const AutoClipConfig(),
        );
    expect(proposals, isEmpty);
    expect(container.read(vexumiAiProvider).jobs, isEmpty);
    expect(container.read(projectProvider).project, same(before));
    expect(cache.getAiAnalysisCache(video.path), isNotNull);

    container.read(settingsProvider.notifier).setAiDisabled(false);
    expect(await ai.analyzeVideoAsset(asset), isNotNull);
  });

  testWidgets('no AI entry point in the main menu, editor or settings; all '
      'return when switched on', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1600, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider.overrideWithValue(_Repo(cache)),
          engineControllerProvider.overrideWithValue(engine),
        ],
        child: const VexumiApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(VexumiApp)),
    );
    final settings = container.read(settingsProvider.notifier);

    expect(_aiText, findsNothing);
    settings.setAiDisabled(false);
    await tester.pumpAndSettle();
    expect(find.text('Twitch → AI Clips'), findsOneWidget);
    settings.setAiDisabled(true);

    await tester.runAsync(
      () => container
          .read(projectProvider.notifier)
          .createAndOpenProject(name: 'No AI'),
    );
    await tester.pumpAndSettle();

    Future<void> expectNoAiInEditor(String reason) async {
      expect(_aiText, findsNothing, reason: reason);
      expect(find.byTooltip('Vexumi AI'), findsNothing, reason: reason);
      expect(find.byTooltip('Twitch → AI Clips'), findsNothing, reason: reason);
      expect(find.byType(VexumiAiPanel), findsNothing, reason: reason);
      expect(tester.takeException(), isNull, reason: reason);
      // The application menu has no AI item either.
      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();
      expect(_aiText, findsNothing, reason: '$reason: menu');
      await tester.tapAt(const Offset(1, 1));
      await tester.pumpAndSettle();
    }

    // The right panel was asked for AI before it was switched off.
    settings.setShowAiPanel(true);
    for (final language in AppLanguage.values) {
      settings.setLanguage(language);
      for (final theme in AppThemeMode.values) {
        settings.setThemeMode(theme);
        for (final width in [1600.0, 1000.0, 600.0]) {
          tester.view.physicalSize = Size(width, 900);
          await tester.pumpAndSettle();
          expect(
            _aiText,
            findsNothing,
            reason: '${language.name} ${theme.name} $width',
          );
          expect(tester.takeException(), isNull);
        }
      }
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pumpAndSettle();
      await expectNoAiInEditor(language.name);
    }

    settings.setLanguage(AppLanguage.en);
    settings.setAiDisabled(false);
    await tester.pumpAndSettle();
    expect(find.byType(VexumiAiPanel), findsOneWidget);
    expect(find.byTooltip('Vexumi AI'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('settings keep only the switch while off (RU/EN, 8 themes)', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    // Wide enough for the provider list of the AI section in the test font.
    tester.view.physicalSize = const Size(1200, 4000);
    addTearDown(tester.view.reset);
    final container = newContainer();
    final settings = container.read(settingsProvider.notifier);
    const toggle = ValueKey('settings-disable-ai');

    for (final language in AppLanguage.values) {
      settings.setLanguage(language);
      for (final theme in AppThemeMode.values) {
        settings.setThemeMode(theme);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildVexumiTheme(themeMode: theme),
              home: const Scaffold(body: SettingsView()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(toggle), findsOneWidget);
        expect(_aiText, findsNothing);
        expect(tester.takeException(), isNull);
      }
    }

    settings.setLanguage(AppLanguage.en);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disable AI'));
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).aiDisabled, isFalse);
    expect(find.text('AI Provider'), findsOneWidget);
  });

  testWidgets('Vertical Video Studio offers no AI while off', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 1600);
    addTearDown(tester.view.reset);
    cache.saveSetting(
      'ai_provider',
      AiProviderKind.openAiCompatible.storageKey,
    );
    const asset = MediaAsset(
      id: 'a',
      name: 'source.mp4',
      filePath: 'C:/missing/source.mp4',
      type: MediaAssetType.video,
      durationUs: 10000000,
      width: 1920,
      height: 1080,
      hasVideo: true,
    );
    const clip = TimelineClip(
      id: 'c',
      assetId: 'a',
      trackId: 'v1',
      kind: ClipKind.video,
      name: 'Source',
      timelineStartUs: 0,
      durationUs: 5000000,
    );
    final container = newContainer();
    final project = container.read(projectProvider.notifier);
    project.newProject(asDraft: true);
    project.applyProjectReplacement(
      container
          .read(projectProvider)
          .project
          .copyWith(assets: [asset], clips: [clip]),
      label: 'Add source',
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () =>
                    showVerticalVideoStudio(context, ref, clip: clip),
                child: const Text('Open studio'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open studio'));
    await tester.pumpAndSettle();

    final suggest = find.text('Suggest webcam region with AI');
    final subtitles = find.text('Generate subtitles after opening');
    expect(suggest, findsNothing);
    expect(subtitles, findsNothing);

    container.read(settingsProvider.notifier).setAiDisabled(false);
    await tester.pumpAndSettle();
    expect(suggest, findsOneWidget);
    expect(subtitles, findsOneWidget);
  });
}
