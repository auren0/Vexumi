import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'ai_models.dart';
import 'secure_credentials_service.dart';
import 'speech_to_text_service.dart';

/// Configuration snapshot passed to an [AiProviderClient].
class AiProviderConfig {
  const AiProviderConfig({
    required this.kind,
    required this.customEndpoint,
    required this.selectedLlmModel,
    required this.selectedSttModel,
    required this.cloudConsentGranted,
    required this.estimatedSpendUsd,
    required this.maxMonthlyBudgetUsd,
    this.apiKey,
    this.whisperBinaryPath = '',
    this.whisperModelPath = '',
    this.timeout = const Duration(seconds: 20),
    this.maxRetries = 2,
  });

  final AiProviderKind kind;
  final String customEndpoint;
  final String selectedLlmModel;
  final String selectedSttModel;
  final bool cloudConsentGranted;
  final double estimatedSpendUsd;
  final double maxMonthlyBudgetUsd;
  final String? apiKey;
  final String whisperBinaryPath;
  final String whisperModelPath;
  final Duration timeout;
  final int maxRetries;

  bool get isCloudProvider =>
      kind == AiProviderKind.openAiCompatible || kind == AiProviderKind.gemini;

  bool get isBudgetExceeded =>
      isCloudProvider &&
      maxMonthlyBudgetUsd > 0 &&
      estimatedSpendUsd >= maxMonthlyBudgetUsd;
}

/// Result of an LLM structured JSON generation request.
class AiLlmJsonResult {
  const AiLlmJsonResult({
    this.data,
    this.errorMessageRu,
    this.errorMessageEn,
    this.estimatedCostUsd = 0.0,
    this.modelUsed = '',
  });

  final Map<String, dynamic>? data;
  final String? errorMessageRu;
  final String? errorMessageEn;
  final double estimatedCostUsd;
  final String modelUsed;

  bool get isSuccess => data != null;
}

/// Unified interface for all AI providers in Vexumi Studio.
abstract class AiProviderClient {
  AiProviderKind get kind;

  /// Validates local configuration before making any network or process call.
  AiProviderHealthStatus? validateConfiguration(AiProviderConfig config);

  /// Checks connection to the provider, discovers available models, and
  /// verifies whether the selected model is available.
  Future<AiProviderHealthStatus> checkHealthAndModels(
    AiProviderConfig config, {
    AiCancellationToken? cancelToken,
  });

  /// Requests a structured JSON response from the provider's language model.
  Future<AiLlmJsonResult> generateStructuredJson({
    required AiProviderConfig config,
    required String systemInstruction,
    required String userPrompt,
    AiCancellationToken? cancelToken,
  });
}

/// Factory and registry for Vexumi AI providers.
class AiProviderRegistry {
  AiProviderRegistry({
    required this.credentialsService,
    required this.sttService,
  });

  final SecureCredentialsService credentialsService;
  final SpeechToTextService sttService;

  AiProviderClient clientFor(AiProviderKind kind) => switch (kind) {
        AiProviderKind.localEngine => LocalEngineAiProvider(
            sttService: sttService,
          ),
        AiProviderKind.openAiCompatible => OpenAiCompatibleProvider(
            credentialsService: credentialsService,
          ),
        AiProviderKind.gemini => GeminiAiProvider(
            credentialsService: credentialsService,
          ),
        AiProviderKind.ollamaLocal => OllamaLocalProvider(
            credentialsService: credentialsService,
          ),
      };
}

/// Helper executing an HTTP request with timeout, bounded exponential retry,
/// cooperative cancellation, and secret redaction.
Future<({int statusCode, String body, int latencyMs})> _executeHttpWithRetry({
  required Future<HttpClientRequest> Function(HttpClient client) buildRequest,
  required Duration timeout,
  required int maxRetries,
  required SecureCredentialsService credentials,
  AiCancellationToken? cancelToken,
}) async {
  var attempt = 0;
  final sw = Stopwatch()..start();

  while (true) {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw const SocketException('Request cancelled by user');
    }
    final client = HttpClient()..connectionTimeout = timeout;
    void cancelHandler() {
      try {
        client.close(force: true);
      } catch (_) {}
    }

    cancelToken?.onCancel(cancelHandler);
    try {
      final request = await buildRequest(client).timeout(timeout);
      if (cancelToken != null && cancelToken.isCancelled) {
        throw const SocketException('Request cancelled by user');
      }
      final response = await request.close().timeout(timeout);
      final body =
          await response.transform(utf8.decoder).join().timeout(timeout);
      final status = response.statusCode;
      // Retry only on transient 5xx or 429 rate-limit responses.
      if ((status == 429 || status >= 500) && attempt < maxRetries) {
        attempt++;
        final delayMs = 250 * (1 << (attempt - 1));
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        continue;
      }
      sw.stop();
      return (
        statusCode: status,
        body: body,
        latencyMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      if (cancelToken != null && cancelToken.isCancelled) {
        rethrow;
      }
      if (attempt < maxRetries &&
          (e is SocketException || e is TimeoutException || e is HttpException)) {
        attempt++;
        final delayMs = 250 * (1 << (attempt - 1));
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        continue;
      }
      final safeMsg = credentials.redactSecrets(e.toString());
      throw HttpException(safeMsg);
    } finally {
      client.close(force: true);
    }
  }
}

/// Searches a raw LLM text completion for the outermost JSON object `{...}`.
Map<String, dynamic>? _tryParseJsonObject(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  try {
    final direct = jsonDecode(trimmed);
    if (direct is Map<String, dynamic>) return direct;
  } catch (_) {}
  final firstBrace = trimmed.indexOf('{');
  final lastBrace = trimmed.lastIndexOf('}');
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    try {
      final sub = trimmed.substring(firstBrace, lastBrace + 1);
      final parsed = jsonDecode(sub);
      if (parsed is Map<String, dynamic>) return parsed;
    } catch (_) {}
  }
  return null;
}

/// 1. Local Offline DSP + whisper.cpp Provider.
class LocalEngineAiProvider implements AiProviderClient {
  LocalEngineAiProvider({required this.sttService});

  final SpeechToTextService sttService;

  @override
  AiProviderKind get kind => AiProviderKind.localEngine;

  @override
  AiProviderHealthStatus? validateConfiguration(AiProviderConfig config) =>
      null;

  @override
  Future<AiProviderHealthStatus> checkHealthAndModels(
    AiProviderConfig config, {
    AiCancellationToken? cancelToken,
  }) async {
    final sw = Stopwatch()..start();
    final whisperStatus = await sttService.checkLocalWhisperAvailability(
      customBinaryPath: config.whisperBinaryPath,
      customModelPath: config.whisperModelPath,
    );
    sw.stop();
    if (whisperStatus.available) {
      final modelName = whisperStatus.modelPath != null
          ? whisperStatus.modelPath!.split(RegExp(r'[/\\]')).last
          : 'ggml-model.bin';
      return AiProviderHealthStatus(
        state: AiProviderHealthState.ready,
        messageRu:
            'Локальный движок готов: DSP-анализ сцен/аудио активен, найден whisper.cpp ($modelName).',
        messageEn:
            'Local engine ready: scene/audio DSP active, whisper.cpp found ($modelName).',
        availableModels: ['vexumi-local-dsp', modelName],
        selectedModelAvailable: true,
        latencyMs: sw.elapsedMilliseconds,
      );
    }
    return AiProviderHealthStatus(
      state: AiProviderHealthState.ready,
      messageRu:
          'Локальный DSP-движок активен (анализ кадров, пиков и пауз работает). Для распознавания речи офлайн укажите путь к whisper-cli.exe и модели ggml-*.bin.',
      messageEn:
          'Local DSP engine active (frame, peak, and pause analysis ready). For offline speech recognition, configure whisper-cli.exe and a ggml-*.bin model path.',
      availableModels: const ['vexumi-local-dsp'],
      selectedModelAvailable: true,
      latencyMs: sw.elapsedMilliseconds,
    );
  }

  @override
  Future<AiLlmJsonResult> generateStructuredJson({
    required AiProviderConfig config,
    required String systemInstruction,
    required String userPrompt,
    AiCancellationToken? cancelToken,
  }) async {
    return const AiLlmJsonResult(
      errorMessageRu:
          'Локальный режим использует детерминированный парсер правил без внешней LLM.',
      errorMessageEn:
          'Local mode uses the deterministic rule parser without an external LLM.',
    );
  }
}

/// 2. OpenAI-Compatible API Provider (`/v1/models`, `/v1/chat/completions`).
class OpenAiCompatibleProvider implements AiProviderClient {
  OpenAiCompatibleProvider({required this.credentialsService});

  final SecureCredentialsService credentialsService;

  @override
  AiProviderKind get kind => AiProviderKind.openAiCompatible;

  String _normalizeBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'https://api.openai.com/v1';
    var url = trimmed.replaceFirst(RegExp(r'/+$'), '');
    if (url.endsWith('/chat/completions')) {
      url = url.substring(0, url.length - '/chat/completions'.length);
    }
    return url;
  }

  @override
  AiProviderHealthStatus? validateConfiguration(AiProviderConfig config) {
    final base = _normalizeBaseUrl(config.customEndpoint);
    final uri = Uri.tryParse(base);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Некорректный URL OpenAI-совместимого сервера.',
        messageEn: 'Invalid OpenAI-compatible endpoint URL.',
      );
    }
    final isLocalhost =
        uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1';
    if (!isLocalhost && !config.cloudConsentGranted) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.consentRequired,
        messageRu:
            'Требуется согласие пользователя на отправку данных в облачный API.',
        messageEn:
            'User consent is required before sending data to a cloud API.',
      );
    }
    if (config.isBudgetExceeded) {
      return AiProviderHealthStatus(
        state: AiProviderHealthState.budgetExceeded,
        messageRu:
            'Превышен лимит расходов (\$${config.estimatedSpendUsd.toStringAsFixed(2)} / \$${config.maxMonthlyBudgetUsd.toStringAsFixed(2)}).',
        messageEn:
            'Spend limit exceeded (\$${config.estimatedSpendUsd.toStringAsFixed(2)} / \$${config.maxMonthlyBudgetUsd.toStringAsFixed(2)}).',
      );
    }
    final hasKey = config.apiKey != null && config.apiKey!.trim().isNotEmpty;
    if (!isLocalhost && !hasKey) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.unconfigured,
        messageRu: 'API-ключ не задан в защищённом хранилище Windows (DPAPI).',
        messageEn: 'API key is not set in Windows protected storage (DPAPI).',
      );
    }
    return null;
  }

  @override
  Future<AiProviderHealthStatus> checkHealthAndModels(
    AiProviderConfig config, {
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) return precheck;

    final base = _normalizeBaseUrl(config.customEndpoint);
    final modelsUrl = '$base/models';
    try {
      final res = await _executeHttpWithRetry(
        buildRequest: (client) async {
          final req = await client.getUrl(Uri.parse(modelsUrl));
          final key = config.apiKey?.trim() ?? '';
          if (key.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $key');
          }
          return req;
        },
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiProviderHealthStatus(
          state: AiProviderHealthState.error,
          messageRu:
              'Сервер вернул HTTP ${res.statusCode} при проверке моделей.',
          messageEn:
              'Server returned HTTP ${res.statusCode} during model check.',
          latencyMs: res.latencyMs,
        );
      }

      final decoded = jsonDecode(res.body);
      final models = <String>[];
      if (decoded is Map && decoded['data'] is List) {
        for (final item in decoded['data'] as List) {
          if (item is Map && item['id'] is String) {
            final id = (item['id'] as String).trim();
            if (id.isNotEmpty) models.add(id);
          }
        }
      }
      models.sort();
      final selected = config.selectedLlmModel.trim();
      final isSelectedAvailable =
          selected.isEmpty ? models.isNotEmpty : models.contains(selected);

      return AiProviderHealthStatus(
        state: AiProviderHealthState.ready,
        messageRu: models.isEmpty
            ? 'Соединение установлено (${res.latencyMs} мс), но список моделей пуст.'
            : 'Подключено (${res.latencyMs} мс). Доступно моделей: ${models.length}.',
        messageEn: models.isEmpty
            ? 'Connected (${res.latencyMs} ms), but model list is empty.'
            : 'Connected (${res.latencyMs} ms). Available models: ${models.length}.',
        availableModels: models,
        selectedModelAvailable: isSelectedAvailable,
        latencyMs: res.latencyMs,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Ошибка подключения к OpenAI-compatible API: $safe',
        messageEn: 'OpenAI-compatible connection error: $safe',
      );
    }
  }

  @override
  Future<AiLlmJsonResult> generateStructuredJson({
    required AiProviderConfig config,
    required String systemInstruction,
    required String userPrompt,
    Uint8List? imagePng,
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) {
      return AiLlmJsonResult(
        errorMessageRu: precheck.messageRu,
        errorMessageEn: precheck.messageEn,
      );
    }
    final model = config.selectedLlmModel.trim();
    if (model.isEmpty) {
      return const AiLlmJsonResult(
        errorMessageRu:
            'Не выбрана модель LLM. Проверьте соединение в настройках и выберите доступную модель.',
        errorMessageEn:
            'No LLM model selected. Check connection in settings and select an available model.',
      );
    }

    final base = _normalizeBaseUrl(config.customEndpoint);
    final url = '$base/chat/completions';

    try {
      final payload = jsonEncode({
        'model': model,
        if (imagePng == null) 'temperature': 0.1,
        'response_format': {'type': 'json_object'},
        'messages': [
          {'role': 'system', 'content': systemInstruction},
          {
            'role': 'user',
            'content': imagePng == null
                ? userPrompt
                : [
                    {'type': 'text', 'text': userPrompt},
                    {
                      'type': 'image_url',
                      'image_url': {'url': 'data:image/png;base64,${base64Encode(imagePng)}'},
                    },
                  ],
          },
        ],
      });

      final res = await _executeHttpWithRetry(
        buildRequest: (client) async {
          final req = await client.postUrl(Uri.parse(url));
          final key = config.apiKey?.trim() ?? '';
          if (key.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $key');
          }
          req.headers.contentType = ContentType.json;
          req.add(utf8.encode(payload));
          return req;
        },
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiLlmJsonResult(
          errorMessageRu: 'Ошибка HTTP ${res.statusCode} от LLM-провайдера.',
          errorMessageEn: 'HTTP ${res.statusCode} error from LLM provider.',
          modelUsed: model,
        );
      }

      final decoded = jsonDecode(res.body);
      if (decoded is! Map) {
        return AiLlmJsonResult(
          errorMessageRu: 'Некорректный JSON-ответ сервера.',
          errorMessageEn: 'Invalid JSON response from server.',
          modelUsed: model,
        );
      }
      final choices = decoded['choices'];
      if (choices is! List || choices.isEmpty) {
        return AiLlmJsonResult(
          errorMessageRu: 'Ответ модели не содержит choices.',
          errorMessageEn: 'Model response contains no choices.',
          modelUsed: model,
        );
      }
      final msg = (choices.first as Map)['message'];
      final content = msg is Map ? msg['content'] : null;
      if (content is! String) {
        return AiLlmJsonResult(
          errorMessageRu: 'Пустой текстовый ответ модели.',
          errorMessageEn: 'Empty content from model.',
          modelUsed: model,
        );
      }
      final parsed = _tryParseJsonObject(content);
      if (parsed == null) {
        return AiLlmJsonResult(
          errorMessageRu: 'Модель не вернула валидный JSON-объект плана.',
          errorMessageEn: 'Model did not return a valid JSON plan object.',
          modelUsed: model,
        );
      }

      // Estimate cost from token usage if reported
      var costUsd = 0.0005;
      final usage = decoded['usage'];
      if (usage is Map) {
        final totalTokens = (usage['total_tokens'] as num?)?.toInt() ?? 500;
        costUsd = (totalTokens / 1000.0) * 0.0006;
      }

      return AiLlmJsonResult(
        data: parsed,
        estimatedCostUsd: costUsd,
        modelUsed: model,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiLlmJsonResult(
        errorMessageRu: 'Ошибка запроса к OpenAI-compatible LLM: $safe',
        errorMessageEn: 'OpenAI-compatible LLM request failed: $safe',
        modelUsed: model,
      );
    }
  }
}

/// 3. Google Gemini REST API Provider (`/v1beta/models`, `:generateContent`).
class GeminiAiProvider implements AiProviderClient {
  GeminiAiProvider({required this.credentialsService});

  final SecureCredentialsService credentialsService;

  @override
  AiProviderKind get kind => AiProviderKind.gemini;

  String _normalizeBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return 'https://generativelanguage.googleapis.com/v1beta';
    }
    return trimmed.replaceFirst(RegExp(r'/+$'), '');
  }

  @override
  AiProviderHealthStatus? validateConfiguration(AiProviderConfig config) {
    final base = _normalizeBaseUrl(config.customEndpoint);
    final uri = Uri.tryParse(base);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Некорректный URL Google Gemini API.',
        messageEn: 'Invalid Google Gemini API endpoint URL.',
      );
    }
    if (!config.cloudConsentGranted) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.consentRequired,
        messageRu:
            'Требуется согласие пользователя на отправку данных в Google Gemini API.',
        messageEn:
            'User consent is required before sending data to Google Gemini API.',
      );
    }
    if (config.isBudgetExceeded) {
      return AiProviderHealthStatus(
        state: AiProviderHealthState.budgetExceeded,
        messageRu:
            'Превышен лимит расходов (\$${config.estimatedSpendUsd.toStringAsFixed(2)} / \$${config.maxMonthlyBudgetUsd.toStringAsFixed(2)}).',
        messageEn:
            'Spend limit exceeded (\$${config.estimatedSpendUsd.toStringAsFixed(2)} / \$${config.maxMonthlyBudgetUsd.toStringAsFixed(2)}).',
      );
    }
    final key = config.apiKey?.trim() ?? '';
    if (key.isEmpty) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.unconfigured,
        messageRu: 'Ключ Gemini API не задан в защищённом хранилище Windows.',
        messageEn: 'Gemini API key is not set in Windows protected storage.',
      );
    }
    return null;
  }

  @override
  Future<AiProviderHealthStatus> checkHealthAndModels(
    AiProviderConfig config, {
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) return precheck;

    final base = _normalizeBaseUrl(config.customEndpoint);
    final url = base.endsWith('/models') ? base : '$base/models';
    final key = config.apiKey!.trim();

    try {
      final res = await _executeHttpWithRetry(
        buildRequest: (client) async {
          final req = await client.getUrl(Uri.parse(url));
          req.headers.set('x-goog-api-key', key);
          return req;
        },
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiProviderHealthStatus(
          state: AiProviderHealthState.error,
          messageRu:
              'Gemini API вернул HTTP ${res.statusCode} при запросе списка моделей.',
          messageEn:
              'Gemini API returned HTTP ${res.statusCode} when listing models.',
          latencyMs: res.latencyMs,
        );
      }

      final decoded = jsonDecode(res.body);
      final models = <String>[];
      if (decoded is Map && decoded['models'] is List) {
        for (final item in decoded['models'] as List) {
          if (item is Map && item['name'] is String) {
            var name = (item['name'] as String).trim();
            if (name.startsWith('models/')) {
              name = name.substring('models/'.length);
            }
            final methods = item['supportedGenerationMethods'];
            final supportsGenerate = methods is! List ||
                methods.contains('generateContent');
            if (name.isNotEmpty && supportsGenerate) {
              models.add(name);
            }
          }
        }
      }
      models.sort();
      final selected = config.selectedLlmModel.trim();
      final isSelectedAvailable =
          selected.isEmpty ? models.isNotEmpty : models.contains(selected);

      return AiProviderHealthStatus(
        state: AiProviderHealthState.ready,
        messageRu:
            'Gemini API подключён (${res.latencyMs} мс). Доступно моделей: ${models.length}.',
        messageEn:
            'Gemini API connected (${res.latencyMs} ms). Available models: ${models.length}.',
        availableModels: models,
        selectedModelAvailable: isSelectedAvailable,
        latencyMs: res.latencyMs,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Ошибка подключения к Gemini API: $safe',
        messageEn: 'Gemini API connection error: $safe',
      );
    }
  }

  @override
  Future<AiLlmJsonResult> generateStructuredJson({
    required AiProviderConfig config,
    required String systemInstruction,
    required String userPrompt,
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) {
      return AiLlmJsonResult(
        errorMessageRu: precheck.messageRu,
        errorMessageEn: precheck.messageEn,
      );
    }
    var model = config.selectedLlmModel.trim();
    if (model.isEmpty) {
      return const AiLlmJsonResult(
        errorMessageRu:
            'Не выбрана модель Gemini. Нажмите «Проверить соединение» в настройках и выберите доступную модель.',
        errorMessageEn:
            'No Gemini model selected. Click "Check Connection" in settings and choose an available model.',
      );
    }
    if (model.startsWith('models/')) {
      model = model.substring('models/'.length);
    }

    final base = _normalizeBaseUrl(config.customEndpoint);
    final url = '$base/models/$model:generateContent';
    final key = config.apiKey!.trim();

    try {
      final payload = jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': systemInstruction},
          ],
        },
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': userPrompt},
            ],
          },
        ],
        'generationConfig': {
          'temperature': 0.1,
          'responseMimeType': 'application/json',
        },
      });

      final res = await _executeHttpWithRetry(
        buildRequest: (client) async {
          final req = await client.postUrl(Uri.parse(url));
          req.headers.set('x-goog-api-key', key);
          req.headers.contentType = ContentType.json;
          req.add(utf8.encode(payload));
          return req;
        },
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiLlmJsonResult(
          errorMessageRu: 'Gemini API вернул ошибку HTTP ${res.statusCode}.',
          errorMessageEn: 'Gemini API returned HTTP ${res.statusCode}.',
          modelUsed: model,
        );
      }

      final decoded = jsonDecode(res.body);
      if (decoded is! Map) {
        return AiLlmJsonResult(
          errorMessageRu: 'Некорректный формат ответа Gemini API.',
          errorMessageEn: 'Invalid response format from Gemini API.',
          modelUsed: model,
        );
      }
      final candidates = decoded['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        return AiLlmJsonResult(
          errorMessageRu: 'Gemini API не вернул кандидатов ответа.',
          errorMessageEn: 'Gemini API returned no response candidates.',
          modelUsed: model,
        );
      }
      final first = candidates.first;
      final content = first is Map ? first['content'] : null;
      final parts = content is Map ? content['parts'] : null;
      if (parts is! List || parts.isEmpty) {
        return AiLlmJsonResult(
          errorMessageRu: 'Ответ Gemini не содержит текстовых частей.',
          errorMessageEn: 'Gemini response contains no text parts.',
          modelUsed: model,
        );
      }
      final text = (parts.first as Map)['text'];
      if (text is! String) {
        return AiLlmJsonResult(
          errorMessageRu: 'Пустой ответ модели Gemini.',
          errorMessageEn: 'Empty text from Gemini model.',
          modelUsed: model,
        );
      }
      final parsed = _tryParseJsonObject(text);
      if (parsed == null) {
        return AiLlmJsonResult(
          errorMessageRu: 'Gemini не вернул валидный JSON-объект плана.',
          errorMessageEn: 'Gemini did not return a valid JSON plan object.',
          modelUsed: model,
        );
      }

      var costUsd = 0.0004;
      final usage = decoded['usageMetadata'];
      if (usage is Map) {
        final totalTokens =
            (usage['totalTokenCount'] as num?)?.toInt() ?? 400;
        costUsd = (totalTokens / 1000.0) * 0.0005;
      }

      return AiLlmJsonResult(
        data: parsed,
        estimatedCostUsd: costUsd,
        modelUsed: model,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiLlmJsonResult(
        errorMessageRu: 'Ошибка запроса к Gemini API: $safe',
        errorMessageEn: 'Gemini API request failed: $safe',
        modelUsed: model,
      );
    }
  }
}

/// 4. Ollama Local Server Provider (`/api/tags`, `/api/chat`).
class OllamaLocalProvider implements AiProviderClient {
  OllamaLocalProvider({required this.credentialsService});

  final SecureCredentialsService credentialsService;

  @override
  AiProviderKind get kind => AiProviderKind.ollamaLocal;

  String _normalizeBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'http://127.0.0.1:11434';
    var url = trimmed.replaceFirst(RegExp(r'/+$'), '');
    if (url.endsWith('/api/chat')) {
      url = url.substring(0, url.length - '/api/chat'.length);
    } else if (url.endsWith('/api/tags')) {
      url = url.substring(0, url.length - '/api/tags'.length);
    } else if (url.endsWith('/api')) {
      url = url.substring(0, url.length - '/api'.length);
    }
    return url;
  }

  @override
  AiProviderHealthStatus? validateConfiguration(AiProviderConfig config) {
    final base = _normalizeBaseUrl(config.customEndpoint);
    final uri = Uri.tryParse(base);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Некорректный URL локального сервера Ollama.',
        messageEn: 'Invalid Ollama server URL.',
      );
    }
    final isLocal =
        uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1';
    if (!isLocal && !config.cloudConsentGranted) {
      return const AiProviderHealthStatus(
        state: AiProviderHealthState.consentRequired,
        messageRu:
            'Для удалённого сервера Ollama требуется согласие на передачу данных.',
        messageEn:
            'Data transfer consent is required for a remote Ollama host.',
      );
    }
    return null;
  }

  @override
  Future<AiProviderHealthStatus> checkHealthAndModels(
    AiProviderConfig config, {
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) return precheck;

    final base = _normalizeBaseUrl(config.customEndpoint);
    final url = '$base/api/tags';

    try {
      final res = await _executeHttpWithRetry(
        buildRequest: (client) async => client.getUrl(Uri.parse(url)),
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiProviderHealthStatus(
          state: AiProviderHealthState.error,
          messageRu: 'Сервер Ollama вернул HTTP ${res.statusCode}.',
          messageEn: 'Ollama server returned HTTP ${res.statusCode}.',
          latencyMs: res.latencyMs,
        );
      }

      final decoded = jsonDecode(res.body);
      final models = <String>[];
      if (decoded is Map && decoded['models'] is List) {
        for (final item in decoded['models'] as List) {
          if (item is Map && item['name'] is String) {
            final name = (item['name'] as String).trim();
            if (name.isNotEmpty) models.add(name);
          }
        }
      }
      models.sort();
      final selected = config.selectedLlmModel.trim();
      final isSelectedAvailable =
          selected.isEmpty ? models.isNotEmpty : models.contains(selected);

      return AiProviderHealthStatus(
        state: models.isEmpty
            ? AiProviderHealthState.unconfigured
            : AiProviderHealthState.ready,
        messageRu: models.isEmpty
            ? 'Сервер Ollama запущен (${res.latencyMs} мс), но локальные модели не установлены (выполните ollama pull).'
            : 'Ollama подключён (${res.latencyMs} мс). Установлено моделей: ${models.length}.',
        messageEn: models.isEmpty
            ? 'Ollama server is running (${res.latencyMs} ms), but no local models are installed.'
            : 'Ollama connected (${res.latencyMs} ms). Installed models: ${models.length}.',
        availableModels: models,
        selectedModelAvailable: isSelectedAvailable,
        latencyMs: res.latencyMs,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiProviderHealthStatus(
        state: AiProviderHealthState.error,
        messageRu: 'Не удалось подключиться к Ollama ($base): $safe',
        messageEn: 'Could not connect to Ollama ($base): $safe',
      );
    }
  }

  @override
  Future<AiLlmJsonResult> generateStructuredJson({
    required AiProviderConfig config,
    required String systemInstruction,
    required String userPrompt,
    AiCancellationToken? cancelToken,
  }) async {
    final precheck = validateConfiguration(config);
    if (precheck != null) {
      return AiLlmJsonResult(
        errorMessageRu: precheck.messageRu,
        errorMessageEn: precheck.messageEn,
      );
    }
    final model = config.selectedLlmModel.trim();
    if (model.isEmpty) {
      return const AiLlmJsonResult(
        errorMessageRu:
            'Не выбрана локальная модель Ollama. Проверьте соединение в настройках и выберите модель.',
        errorMessageEn:
            'No Ollama model selected. Check connection in settings and choose an installed model.',
      );
    }

    final base = _normalizeBaseUrl(config.customEndpoint);
    final url = '$base/api/chat';

    try {
      final payload = jsonEncode({
        'model': model,
        'stream': false,
        'format': 'json',
        'options': {'temperature': 0.1},
        'messages': [
          {'role': 'system', 'content': systemInstruction},
          {'role': 'user', 'content': userPrompt},
        ],
      });

      final res = await _executeHttpWithRetry(
        buildRequest: (client) async {
          final req = await client.postUrl(Uri.parse(url));
          req.headers.contentType = ContentType.json;
          req.add(utf8.encode(payload));
          return req;
        },
        timeout: config.timeout,
        maxRetries: config.maxRetries,
        credentials: credentialsService,
        cancelToken: cancelToken,
      );

      if (res.statusCode < 200 || res.statusCode >= 300) {
        return AiLlmJsonResult(
          errorMessageRu: 'Сервер Ollama вернул ошибку HTTP ${res.statusCode}.',
          errorMessageEn: 'Ollama server returned HTTP ${res.statusCode}.',
          modelUsed: model,
        );
      }

      final decoded = jsonDecode(res.body);
      if (decoded is! Map) {
        return AiLlmJsonResult(
          errorMessageRu: 'Некорректный JSON-ответ от Ollama.',
          errorMessageEn: 'Invalid JSON response from Ollama.',
          modelUsed: model,
        );
      }
      final msg = decoded['message'];
      final content = msg is Map ? msg['content'] : decoded['response'];
      if (content is! String) {
        return AiLlmJsonResult(
          errorMessageRu: 'Пустой ответ от модели Ollama.',
          errorMessageEn: 'Empty response from Ollama model.',
          modelUsed: model,
        );
      }
      final parsed = _tryParseJsonObject(content);
      if (parsed == null) {
        return AiLlmJsonResult(
          errorMessageRu: 'Модель Ollama не вернула валидный JSON-объект.',
          errorMessageEn: 'Ollama model did not return a valid JSON object.',
          modelUsed: model,
        );
      }

      return AiLlmJsonResult(
        data: parsed,
        estimatedCostUsd: 0.0,
        modelUsed: model,
      );
    } catch (e) {
      final safe = credentialsService.redactSecrets(e.toString());
      return AiLlmJsonResult(
        errorMessageRu: 'Ошибка запроса к Ollama: $safe',
        errorMessageEn: 'Ollama request failed: $safe',
        modelUsed: model,
      );
    }
  }
}
