import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/ai/ai_providers.dart';
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/ai/speech_to_text_service.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/track.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late ProviderContainer container;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_ai_assistant_test_');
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

  List<TranscriptSegment> buildSyntheticStreamTranscript() {
    return const [
      // 0s..12s: Low-interest repetitive intro
      TranscriptSegment(
        startUs: 500000,
        endUs: 11500000,
        text: 'проверка звука проверка звука раз два раз два слышно видно',
        confidence: 0.92,
        words: [
          SubtitleWordTiming(
              word: 'проверка', startOffsetUs: 0, endOffsetUs: 1200000),
          SubtitleWordTiming(
              word: 'звука', startOffsetUs: 1250000, endOffsetUs: 2400000),
          SubtitleWordTiming(
              word: 'проверка', startOffsetUs: 2500000, endOffsetUs: 3700000),
          SubtitleWordTiming(
              word: 'звука', startOffsetUs: 3800000, endOffsetUs: 5000000),
          SubtitleWordTiming(
              word: 'раз', startOffsetUs: 5200000, endOffsetUs: 6200000),
          SubtitleWordTiming(
              word: 'два', startOffsetUs: 6300000, endOffsetUs: 7500000),
          SubtitleWordTiming(
              word: 'слышно', startOffsetUs: 7600000, endOffsetUs: 9200000),
          SubtitleWordTiming(
              word: 'видно', startOffsetUs: 9300000, endOffsetUs: 11000000),
        ],
      ),
      // 15s..32s: Funny moment #1
      TranscriptSegment(
        startUs: 15000000,
        endUs: 31000000,
        text:
            'Ахаха вы видели этот смешной баг?! Босс просто улетел в космос, это лучший прикол за весь стрим!',
        confidence: 0.96,
        words: [
          SubtitleWordTiming(
              word: 'Ахаха', startOffsetUs: 0, endOffsetUs: 1500000),
          SubtitleWordTiming(
              word: 'вы', startOffsetUs: 1600000, endOffsetUs: 2400000),
          SubtitleWordTiming(
              word: 'видели', startOffsetUs: 2500000, endOffsetUs: 4000000),
          SubtitleWordTiming(
              word: 'этот', startOffsetUs: 4100000, endOffsetUs: 5200000),
          SubtitleWordTiming(
              word: 'смешной', startOffsetUs: 5300000, endOffsetUs: 7000000),
          SubtitleWordTiming(
              word: 'баг?!', startOffsetUs: 7100000, endOffsetUs: 8800000),
          SubtitleWordTiming(
              word: 'Босс', startOffsetUs: 9000000, endOffsetUs: 10500000),
          SubtitleWordTiming(
              word: 'улетел', startOffsetUs: 10600000, endOffsetUs: 12500000),
          SubtitleWordTiming(
              word: 'это', startOffsetUs: 12600000, endOffsetUs: 13800000),
          SubtitleWordTiming(
              word: 'прикол!', startOffsetUs: 13900000, endOffsetUs: 16000000),
        ],
      ),
      // 40s..58s: Funny & Gaming clutch moment #2
      TranscriptSegment(
        startUs: 40000000,
        endUs: 57000000,
        text:
            'Да ладно! Хаха невероятный клатч один в три и смешной камбэк на последней секунде раунда!',
        confidence: 0.95,
        words: [
          SubtitleWordTiming(
              word: 'Да', startOffsetUs: 0, endOffsetUs: 1000000),
          SubtitleWordTiming(
              word: 'ладно!', startOffsetUs: 1100000, endOffsetUs: 2600000),
          SubtitleWordTiming(
              word: 'Хаха', startOffsetUs: 2800000, endOffsetUs: 4500000),
          SubtitleWordTiming(
              word: 'невероятный',
              startOffsetUs: 4600000,
              endOffsetUs: 7200000),
          SubtitleWordTiming(
              word: 'клатч', startOffsetUs: 7300000, endOffsetUs: 9400000),
          SubtitleWordTiming(
              word: 'и', startOffsetUs: 9500000, endOffsetUs: 10200000),
          SubtitleWordTiming(
              word: 'смешной', startOffsetUs: 10300000, endOffsetUs: 12800000),
          SubtitleWordTiming(
              word: 'камбэк', startOffsetUs: 12900000, endOffsetUs: 15000000),
          SubtitleWordTiming(
              word: 'раунда!', startOffsetUs: 15100000, endOffsetUs: 17000000),
        ],
      ),
      // 65s..82s: Funny moment #3
      TranscriptSegment(
        startUs: 65000000,
        endUs: 82000000,
        text:
            'Ого какая смешная шутка от тиммейта, ахах я чуть не упал со стула от смеха!',
        confidence: 0.94,
        words: [
          SubtitleWordTiming(
              word: 'Ого', startOffsetUs: 0, endOffsetUs: 1500000),
          SubtitleWordTiming(
              word: 'какая', startOffsetUs: 1600000, endOffsetUs: 3200000),
          SubtitleWordTiming(
              word: 'смешная', startOffsetUs: 3300000, endOffsetUs: 5500000),
          SubtitleWordTiming(
              word: 'шутка', startOffsetUs: 5600000, endOffsetUs: 7800000),
          SubtitleWordTiming(
              word: 'ахах', startOffsetUs: 8000000, endOffsetUs: 10500000),
          SubtitleWordTiming(
              word: 'чуть', startOffsetUs: 10600000, endOffsetUs: 12500000),
          SubtitleWordTiming(
              word: 'не', startOffsetUs: 12600000, endOffsetUs: 13500000),
          SubtitleWordTiming(
              word: 'упал', startOffsetUs: 13600000, endOffsetUs: 15200000),
          SubtitleWordTiming(
              word: 'смеха!', startOffsetUs: 15300000, endOffsetUs: 17000000),
        ],
      ),
    ];
  }

  List<double> buildSyntheticStreamPeaks() {
    // 100 bins over 100 seconds (1 bin = 1s)
    return List<double>.generate(100, (sec) {
      // Silence gaps around 12..15s, 32..40s, 58..65s, 83..86s
      if ((sec >= 12 && sec < 15) ||
          (sec >= 32 && sec < 40) ||
          (sec >= 58 && sec < 65) ||
          (sec >= 83 && sec < 86)) {
        return 0.02;
      }
      // Loud bursts during funny/clutch moments (15..31s, 40..57s, 65..82s)
      if ((sec >= 16 && sec <= 28) ||
          (sec >= 42 && sec <= 55) ||
          (sec >= 67 && sec <= 80)) {
        return sec.isEven ? 0.92 : 0.74;
      }
      return 0.22;
    });
  }

  test(
      'Part 2: Windows DPAPI encrypts secrets on disk and redacts secrets from logs',
      () async {
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: tmp.path);

    if (Platform.isWindows) {
      expect(vault.isUsingWindowsDpapi, isTrue);
    }

    const secretKey = 'sk-live-super-secret-key-9876543210';
    vault.setSecret('ai_key_openai', secretKey);
    expect(vault.getSecret('ai_key_openai'), secretKey);

    final vaultFile = File(vault.vaultFilePath!);
    expect(vaultFile.existsSync(), isTrue);
    final rawDiskContent = vaultFile.readAsStringSync();
    expect(rawDiskContent.startsWith('DPAPIv1:'), isTrue);
    expect(rawDiskContent.contains(secretKey), isFalse);

    // Reload from disk in a fresh instance
    final vaultReloaded = SecureCredentialsService();
    await vaultReloaded.init(overrideDirectory: tmp.path);
    expect(vaultReloaded.getSecret('ai_key_openai'), secretKey);

    // Verify secret redaction
    final leakedMsg =
        'HTTP 401 failure with key $secretKey and Bearer tok_1234567890 and AIzaSyD123456789012345678';
    final safeMsg = vaultReloaded.redactSecrets(leakedMsg);
    expect(safeMsg.contains(secretKey), isFalse);
    expect(safeMsg.contains('tok_1234567890'), isFalse);
    expect(safeMsg.contains('AIzaSyD123456789012345678'), isFalse);
    expect(safeMsg.contains('[REDACTED'), isTrue);
  });

  test(
      'Part 2: OpenAI-compatible, Gemini, and Ollama providers handle model discovery, retry, budget, and consent',
      () async {
    var transientAttempts = 0;
    String? geminiHeaderKeyReceived;
    String? geminiQueryReceived;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((HttpRequest req) async {
      final path = req.uri.path;
      if (path == '/v1/models') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': [
            {'id': 'gpt-4o-mini'},
            {'id': 'gpt-4.1-mini'},
          ],
        }));
        await req.response.close();
      } else if (path == '/v1/chat/completions') {
        transientAttempts++;
        if (transientAttempts == 1) {
          // Simulate transient 503 on first attempt to verify bounded retry
          req.response.statusCode = 503;
          req.response.write('Service temporarily unavailable');
          await req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({
                  'operationKind': 'compound_edit',
                  'count': 3,
                  'durationSec': 30,
                  'aspect': '9:16',
                  'focus': 'funny',
                  'withSubtitles': true,
                  'withWebcam': true,
                  'webcamPosition': 'top',
                }),
              },
            },
          ],
          'usage': {'total_tokens': 240},
        }));
        await req.response.close();
      } else if (path == '/v1beta/models') {
        geminiHeaderKeyReceived = req.headers.value('x-goog-api-key');
        geminiQueryReceived = req.uri.query;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'models': [
            {
              'name': 'models/gemini-2.5-flash',
              'supportedGenerationMethods': ['generateContent'],
            },
          ],
        }));
        await req.response.close();
      } else if (path.endsWith(':generateContent')) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {
                    'text': jsonEncode({
                      'operationKind': 'subtitles',
                      'language': 'ru',
                    }),
                  },
                ],
              },
            },
          ],
          'usageMetadata': {'totalTokenCount': 180},
        }));
        await req.response.close();
      } else if (path == '/api/tags') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'models': [
            {'name': 'qwen2.5:7b'},
            {'name': 'llama3.2:3b'},
          ],
        }));
        await req.response.close();
      } else if (path == '/api/chat') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'message': {
            'content': jsonEncode({
              'operationKind': 'remove_pauses',
            }),
          },
        }));
        await req.response.close();
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final baseUrl = 'http://127.0.0.1:${server.port}';
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: tmp.path);
    final registry = AiProviderRegistry(
      credentialsService: vault,
      sttService: SpeechToTextService(),
    );

    // 1. OpenAI-compatible provider: model discovery + retry on 503
    final openAiClient = registry.clientFor(AiProviderKind.openAiCompatible);
    final openAiCfg = AiProviderConfig(
      kind: AiProviderKind.openAiCompatible,
      customEndpoint: '$baseUrl/v1',
      selectedLlmModel: 'gpt-4o-mini',
      selectedSttModel: 'whisper-1',
      cloudConsentGranted: true,
      estimatedSpendUsd: 0.0,
      maxMonthlyBudgetUsd: 10.0,
      apiKey: 'sk-test-openai-key-123456',
    );
    final openAiHealth = await openAiClient.checkHealthAndModels(openAiCfg);
    expect(openAiHealth.isReady, isTrue);
    expect(
        openAiHealth.availableModels, containsAll(['gpt-4.1-mini', 'gpt-4o-mini']));

    final openAiGen = await openAiClient.generateStructuredJson(
      config: openAiCfg,
      systemInstruction: 'Return JSON',
      userPrompt: 'Make 3 funny clips',
    );
    expect(openAiGen.isSuccess, isTrue);
    expect(transientAttempts, 2); // Retried after initial 503!
    expect(openAiGen.data!['operationKind'], 'compound_edit');

    // 2. Budget limit enforcement
    final overBudgetCfg = AiProviderConfig(
      kind: AiProviderKind.openAiCompatible,
      customEndpoint: 'https://api.openai.com/v1',
      selectedLlmModel: 'gpt-4o-mini',
      selectedSttModel: 'whisper-1',
      cloudConsentGranted: true,
      estimatedSpendUsd: 12.0,
      maxMonthlyBudgetUsd: 10.0,
      apiKey: 'sk-test-openai-key-123456',
    );
    final overBudgetHealth =
        await openAiClient.checkHealthAndModels(overBudgetCfg);
    expect(overBudgetHealth.state, AiProviderHealthState.budgetExceeded);

    // 3. Google Gemini provider: header auth (no key in query string) + generation
    final geminiClient = registry.clientFor(AiProviderKind.gemini);
    final geminiCfg = AiProviderConfig(
      kind: AiProviderKind.gemini,
      customEndpoint: '$baseUrl/v1beta',
      selectedLlmModel: 'gemini-2.5-flash',
      selectedSttModel: 'whisper-1',
      cloudConsentGranted: true,
      estimatedSpendUsd: 0.0,
      maxMonthlyBudgetUsd: 10.0,
      apiKey: 'AIzaSyTestGeminiKey1234567890',
    );
    final geminiHealth = await geminiClient.checkHealthAndModels(geminiCfg);
    expect(geminiHealth.isReady, isTrue);
    expect(geminiHealth.availableModels, contains('gemini-2.5-flash'));
    expect(geminiHeaderKeyReceived, 'AIzaSyTestGeminiKey1234567890');
    expect(geminiQueryReceived, isEmpty);

    final geminiGen = await geminiClient.generateStructuredJson(
      config: geminiCfg,
      systemInstruction: 'Return JSON',
      userPrompt: 'Add subtitles',
    );
    expect(geminiGen.isSuccess, isTrue);
    expect(geminiGen.data!['operationKind'], 'subtitles');

    // 4. Ollama Local Provider: tags discovery + structured JSON chat
    final ollamaClient = registry.clientFor(AiProviderKind.ollamaLocal);
    final ollamaCfg = AiProviderConfig(
      kind: AiProviderKind.ollamaLocal,
      customEndpoint: baseUrl,
      selectedLlmModel: 'qwen2.5:7b',
      selectedSttModel: 'whisper-1',
      cloudConsentGranted: false,
      estimatedSpendUsd: 0.0,
      maxMonthlyBudgetUsd: 10.0,
    );
    final ollamaHealth = await ollamaClient.checkHealthAndModels(ollamaCfg);
    expect(ollamaHealth.isReady, isTrue);
    expect(ollamaHealth.availableModels, contains('qwen2.5:7b'));

    final ollamaGen = await ollamaClient.generateStructuredJson(
      config: ollamaCfg,
      systemInstruction: 'Return JSON',
      userPrompt: 'Remove pauses',
    );
    expect(ollamaGen.isSuccess, isTrue);
    expect(ollamaGen.data!['operationKind'], 'remove_pauses');
  });

  test(
      'Part 4: Subtitle post-processing restores punctuation, wraps balanced lines, and preserves word timings',
      () {
    const raw = [
      TranscriptSegment(
        startUs: 1000000,
        endUs: 7000000,
        text:
            'почему этот игровой момент стал самым популярным клипом недели на нашем канале',
        confidence: 0.95,
        words: [
          SubtitleWordTiming(
              word: 'почему', startOffsetUs: 0, endOffsetUs: 500000),
          SubtitleWordTiming(
              word: 'этот', startOffsetUs: 520000, endOffsetUs: 900000),
          SubtitleWordTiming(
              word: 'игровой', startOffsetUs: 950000, endOffsetUs: 1500000),
          SubtitleWordTiming(
              word: 'момент', startOffsetUs: 1550000, endOffsetUs: 2100000),
          SubtitleWordTiming(
              word: 'стал', startOffsetUs: 2150000, endOffsetUs: 2600000),
          SubtitleWordTiming(
              word: 'самым', startOffsetUs: 2650000, endOffsetUs: 3200000),
          SubtitleWordTiming(
              word: 'популярным', startOffsetUs: 3250000, endOffsetUs: 4100000),
          SubtitleWordTiming(
              word: 'клипом', startOffsetUs: 4150000, endOffsetUs: 4700000),
          SubtitleWordTiming(
              word: 'недели', startOffsetUs: 4750000, endOffsetUs: 5300000),
          SubtitleWordTiming(
              word: 'на', startOffsetUs: 5350000, endOffsetUs: 5500000),
          SubtitleWordTiming(
              word: 'нашем', startOffsetUs: 5550000, endOffsetUs: 5800000),
          SubtitleWordTiming(
              word: 'канале', startOffsetUs: 5850000, endOffsetUs: 6000000),
        ],
      ),
    ];

    final processed = SpeechToTextService.postProcessAndWrapSubtitles(
      raw,
      maxCharsPerLine: 28,
      maxWordsPerSegment: 6,
    );

    expect(processed.length, 2);
    expect(processed.first.text.startsWith('Почему'), isTrue);
    expect(processed.last.text.endsWith('?'), isTrue);
    for (final seg in processed) {
      final lines = seg.text.split('\n');
      expect(lines.length, lessThanOrEqualTo(2));
      expect(seg.words, isNotEmpty);
      expect(seg.words.first.startOffsetUs, 0);
      expect(seg.words.last.endOffsetUs, lessThanOrEqualTo(seg.durationUs));
    }

    // Verify all 5 subtitle style presets build valid ClipTextData
    for (final preset in SubtitleStylePreset.values) {
      final data = preset.buildClipTextData(
        content: processed.first.text,
        aspect: TargetAspectPreset.vertical9x16,
        wordTimings: processed.first.words,
      );
      expect(data.content, processed.first.text);
      expect(data.strokeEnabled, isTrue);
      expect(data.wordTimings.length, processed.first.words.length);
    }
  });

  test(
      'Parts 3, 5, 6 & 7: Compound prompt ("Найди смешные моменты, сделай три вертикальных клипа по 30 секунд, добавь субтитры и расположи вебкамеру сверху") builds plan, executes atomically, produces quality metrics, and reverts in ONE Undo',
      () async {
    final projNotifier = container.read(projectProvider.notifier);
    projNotifier.newProject(name: 'Stream Highlights Test');

    final assetPath = '${tmp.path}${Platform.pathSeparator}stream_100s.mp4';
    File(assetPath).writeAsBytesSync([0, 1, 2, 3]);

    final streamAsset = MediaAsset(
      id: 'asset-stream-1',
      name: 'StreamSession.mp4',
      filePath: assetPath,
      type: MediaAssetType.video,
      durationUs: 100000000, // 100s
      width: 1920,
      height: 1080,
      hasVideo: true,
      hasAudio: true,
      waveformPeaks: buildSyntheticStreamPeaks(),
    );

    final baseProject = container.read(projectProvider).project;
    final videoTrack =
        baseProject.tracks.firstWhere((t) => t.kind == TrackKind.video);
    final initialClip = TimelineClip(
      id: 'initial-full-stream',
      trackId: videoTrack.id,
      kind: ClipKind.video,
      name: 'StreamSession.mp4',
      assetId: streamAsset.id,
      timelineStartUs: 0,
      durationUs: streamAsset.durationUs,
      sourceInUs: 0,
      maxSourceDurationUs: streamAsset.durationUs,
    );

    projNotifier.applyProjectReplacement(
      baseProject.copyWith(
        assets: [streamAsset],
        clips: [initialClip],
      ),
      label: 'Import stream video',
    );

    final aiNotifier = container.read(vexumiAiProvider.notifier);
    final referenceTranscript = buildSyntheticStreamTranscript();
    aiNotifier.registerReferenceTranscript(assetPath, referenceTranscript);

    // 1. Submit the compound natural-language prompt
    const compoundPrompt =
        'Найди смешные моменты, сделай три вертикальных клипа по 30 секунд, добавь субтитры и расположи вебкамеру сверху';
    await aiNotifier.submitNaturalLanguagePrompt(compoundPrompt);

    final aiStateWithPlan = container.read(vexumiAiProvider);
    final plan = aiStateWithPlan.pendingPlan;
    expect(plan, isNotNull);
    expect(plan!.operationKind, 'compound_edit');
    expect(plan.parameters['count'], 3);
    expect(plan.parameters['durationSec'], 30);
    expect(plan.parameters['aspect'], '9:16');
    expect(plan.parameters['focus'], 'funny');
    expect(plan.parameters['withSubtitles'], isTrue);
    expect(plan.parameters['withWebcam'], isTrue);
    expect(plan.parameters['webcamPosition'], 'top');

    // Before confirmation, the timeline must remain untouched (1 initial clip, 1920x1080)
    expect(container.read(projectProvider).project.clips.length, 1);
    expect(container.read(projectProvider).project.width, 1920);
    expect(container.read(projectProvider).project.height, 1080);

    // 2. Confirm and execute the plan
    await aiNotifier.confirmAndExecutePendingPlan();

    final editedProject = container.read(projectProvider).project;
    // Aspect ratio changed to 9:16 (1080x1920)
    expect(editedProject.width, 1080);
    expect(editedProject.height, 1920);

    // Check tracks: base video track + Webcam Layer + AI Subtitles track
    final camTrack = editedProject.tracks
        .where((t) =>
            t.kind == TrackKind.video && t.name.startsWith('Webcam'))
        .firstOrNull;
    final subTrack = editedProject.tracks
        .where((t) => t.kind == TrackKind.text)
        .firstOrNull;
    expect(camTrack, isNotNull);
    expect(subTrack, isNotNull);
    expect(camTrack!.order, greaterThan(videoTrack.order));
    expect(subTrack!.order, greaterThan(camTrack.order));

    // Check 3 main gameplay clips + 3 top-split webcam overlay clips + subtitle clips
    final gameplayClips = editedProject.clips
        .where((c) => c.kind == ClipKind.video && c.trackId == videoTrack.id)
        .toList();
    final webcamClips = editedProject.clips
        .where((c) => c.kind == ClipKind.video && c.trackId == camTrack.id)
        .toList();
    final subtitleClips = editedProject.clips
        .where((c) => c.kind == ClipKind.text && c.trackId == subTrack.id)
        .toList();

    expect(gameplayClips.length, 3);
    expect(webcamClips.length, 3);
    expect(subtitleClips, isNotEmpty);

    // Verify top webcam placement (posY < 0 = upper half) & gameplay placement (posY > 0 = lower half)
    for (var i = 0; i < 3; i++) {
      expect(webcamClips[i].transform.posY, lessThan(0.0));
      expect(gameplayClips[i].transform.posY, greaterThan(0.0));
      expect(webcamClips[i].volume, 0.0); // Overlay muted so audio doesn't double
      // Webcam crop isolates a sub-region of the source frame
      expect(
        webcamClips[i].crop.left +
            webcamClips[i].crop.right +
            webcamClips[i].crop.top +
            webcamClips[i].crop.bottom,
        greaterThan(0.5),
      );
    }

    // Verify quality metrics report (Part 7)
    final metrics = container.read(vexumiAiProvider).lastQualityMetrics;
    expect(metrics, isNotNull);
    expect(metrics!.boundaryQualityScore, 1.0); // Never cuts a spoken word!
    expect(metrics.duplicateHighlightCount, 0); // Zero duplicate clips!
    expect(metrics.webcamLayoutAccuracy, 1.0);
    expect(metrics.previewExportMatch, isTrue);

    // 3. Verify that ONE single Undo (Ctrl+Z) reverts the entire compound edit!
    expect(container.read(projectProvider).canUndo, isTrue);
    projNotifier.undo();

    final revertedProject = container.read(projectProvider).project;
    expect(revertedProject.width, 1920);
    expect(revertedProject.height, 1080);
    expect(revertedProject.clips.length, 1);
    expect(revertedProject.clips.first.id, 'initial-full-stream');
  });
}
