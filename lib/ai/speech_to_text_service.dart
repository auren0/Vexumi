import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/models/effects.dart';
import 'ai_models.dart';

/// Result of a real speech-to-text request. [error] is non-null when no
/// transcription could be produced; callers must never invent text.
class SttResult {
  const SttResult({
    this.segments = const [],
    this.error,
    this.engineLabel = '',
    this.usedCloud = false,
  });

  final List<TranscriptSegment> segments;
  final String? error;
  final String engineLabel;
  final bool usedCloud;

  bool get isSuccess => error == null && segments.isNotEmpty;
}

/// Real ASR bridge with two supported backends:
///  * OpenAI-compatible `/audio/transcriptions` (Whisper) for cloud use.
///  * A locally installed whisper.cpp CLI + ggml model, if present.
///
/// If neither is available the caller receives an explicit error. This service
/// never fabricates a transcript.
class SpeechToTextService {
  Future<({bool available, String? binaryPath, String? modelPath})>
      checkLocalWhisperAvailability({
    String? customBinaryPath,
    String? customModelPath,
    String? dataRoot,
  }) async {
    final binary = _locateWhisperBinary(customBinaryPath, dataRoot);
    final model = _locateWhisperModel(customModelPath, dataRoot);
    return (
      available: binary != null && model != null,
      binaryPath: binary,
      modelPath: model,
    );
  }

  Future<SttResult> transcribe({
    required String filePath,
    required String language,
    required AiProviderKind provider,
    required String customEndpoint,
    required bool cloudConsentGranted,
    String? apiKey,
    String sttModel = 'whisper-1',
    String? localBinaryPath,
    String? localModelPath,
    String? dataRoot,
    Duration timeout = const Duration(seconds: 30),
    int maxRetries = 2,
    AiCancellationToken? cancelToken,
  }) async {
    if (!File(filePath).existsSync()) {
      return const SttResult(error: 'Media file is missing');
    }
    if (cancelToken != null && cancelToken.isCancelled) {
      return const SttResult(error: 'Speech recognition cancelled');
    }
    if (provider == AiProviderKind.openAiCompatible) {
      final uri = Uri.tryParse(
          customEndpoint.trim().isEmpty ? 'https://api.openai.com/v1' : customEndpoint.trim());
      final isLocalhost = uri != null &&
          (uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1');
      if (!isLocalhost && !cloudConsentGranted) {
        return const SttResult(
          error:
              'Cloud speech recognition requires explicit consent in AI settings',
        );
      }
      if (!isLocalhost && (apiKey == null || apiKey.isEmpty)) {
        return const SttResult(
          error: 'API key is not configured for the selected provider',
        );
      }
      return _transcribeOpenAi(
        filePath: filePath,
        language: language,
        apiKey: apiKey ?? '',
        endpoint: customEndpoint,
        sttModel: sttModel.trim().isEmpty ? 'whisper-1' : sttModel.trim(),
        timeout: timeout,
        maxRetries: maxRetries,
        cancelToken: cancelToken,
      );
    }
    if (provider == AiProviderKind.localEngine ||
        provider == AiProviderKind.ollamaLocal ||
        provider == AiProviderKind.gemini) {
      // Try local whisper.cpp whenever localEngine, Ollama, or Gemini is active
      // (since Ollama and Gemini REST APIs do not expose /audio/transcriptions).
      final localRes = await _transcribeLocalWhisper(
        filePath: filePath,
        language: language,
        explicitBinary: localBinaryPath,
        explicitModel: localModelPath,
        dataRoot: dataRoot,
        timeout: timeout,
        cancelToken: cancelToken,
      );
      if (localRes.isSuccess || provider == AiProviderKind.localEngine) {
        return localRes;
      }
      return SttResult(
        error:
            '${provider.displayName} does not provide a direct Whisper endpoint, and local whisper.cpp is not configured (${localRes.error}). Configure whisper.cpp or switch to an OpenAI-compatible Whisper provider.',
      );
    }
    return SttResult(
      error:
          '${provider.displayName} is not a speech-to-text provider. Select OpenAI-compatible Whisper or install a local whisper.cpp model.',
    );
  }

  Future<SttResult> _transcribeOpenAi({
    required String filePath,
    required String language,
    required String apiKey,
    required String endpoint,
    required String sttModel,
    required Duration timeout,
    required int maxRetries,
    AiCancellationToken? cancelToken,
  }) async {
    var base = endpoint.trim().isEmpty
        ? 'https://api.openai.com/v1'
        : endpoint.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.endsWith('/chat/completions')) {
      base = base.substring(0, base.length - '/chat/completions'.length);
    }
    final url = base.endsWith('/audio/transcriptions')
        ? base
        : '$base/audio/transcriptions';
    final file = File(filePath);
    final bytes = await file.readAsBytes();
    const boundary = '----VexumiSttBoundary7MA4YWxkTrZu0gW';
    final fields = <String, String>{
      'model': sttModel,
      'language': language == 'ru' ? 'ru' : 'en',
      'response_format': 'verbose_json',
      'timestamp_granularities[]': 'word',
    };

    final body = BytesBuilder(copy: false);
    void writeText(String text) => body.add(utf8.encode(text));
    for (final entry in fields.entries) {
      writeText('--$boundary\r\n');
      writeText('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
      writeText('${entry.value}\r\n');
    }
    writeText('--$boundary\r\n');
    writeText(
        'Content-Disposition: form-data; name="file"; filename="${p.basename(filePath)}"\r\n');
    writeText('Content-Type: ${_mimeFor(filePath)}\r\n\r\n');
    body.add(bytes);
    writeText('\r\n--$boundary--\r\n');
    final payload = body.takeBytes();

    var attempt = 0;
    while (true) {
      if (cancelToken != null && cancelToken.isCancelled) {
        return const SttResult(
          error: 'Speech recognition cancelled',
          engineLabel: 'OpenAI Whisper',
          usedCloud: true,
        );
      }
      final client = HttpClient()..connectionTimeout = timeout;
      cancelToken?.onCancel(() {
        try {
          client.close(force: true);
        } catch (_) {}
      });
      try {
        final request = await client.postUrl(Uri.parse(url)).timeout(timeout);
        if (apiKey.isNotEmpty) {
          request.headers.set('Authorization', 'Bearer $apiKey');
        }
        request.headers.set(
            'Content-Type', 'multipart/form-data; boundary=$boundary');
        request.headers.contentLength = payload.length;
        request.add(payload);
        final response = await request.close().timeout(timeout);
        final responseText =
            await response.transform(utf8.decoder).join().timeout(timeout);
        if ((response.statusCode == 429 || response.statusCode >= 500) &&
            attempt < maxRetries) {
          attempt++;
          await Future<void>.delayed(
              Duration(milliseconds: 250 * (1 << (attempt - 1))));
          continue;
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return SttResult(
            error: _redactKey(
                _extractApiError(responseText, response.statusCode), apiKey),
            engineLabel: 'OpenAI Whisper ($sttModel)',
            usedCloud: true,
          );
        }
        final decoded = jsonDecode(responseText);
        if (decoded is! Map<String, dynamic>) {
          return SttResult(
            error: 'Unexpected speech recognition response',
            engineLabel: 'OpenAI Whisper ($sttModel)',
            usedCloud: true,
          );
        }
        final rawSegments = _parseVerboseJson(decoded);
        if (rawSegments.isEmpty) {
          return SttResult(
            error: 'Speech recognition returned no speech segments',
            engineLabel: 'OpenAI Whisper ($sttModel)',
            usedCloud: true,
          );
        }
        final formatted = postProcessAndWrapSubtitles(rawSegments);
        return SttResult(
          segments: formatted,
          engineLabel: 'OpenAI Whisper ($sttModel)',
          usedCloud: true,
        );
      } catch (e) {
        if (cancelToken != null && cancelToken.isCancelled) {
          return const SttResult(
            error: 'Speech recognition cancelled',
            engineLabel: 'OpenAI Whisper',
            usedCloud: true,
          );
        }
        if (attempt < maxRetries &&
            (e is SocketException ||
                e is TimeoutException ||
                e is HttpException)) {
          attempt++;
          await Future<void>.delayed(
              Duration(milliseconds: 250 * (1 << (attempt - 1))));
          continue;
        }
        return SttResult(
          error:
              'Speech recognition request failed: ${_redactKey(e.toString(), apiKey)}',
          engineLabel: 'OpenAI Whisper ($sttModel)',
          usedCloud: true,
        );
      } finally {
        client.close(force: true);
      }
    }
  }

  String _redactKey(String msg, String apiKey) {
    var out = msg;
    if (apiKey.length >= 6 && out.contains(apiKey)) {
      out = out.replaceAll(apiKey, '[REDACTED_KEY]');
    }
    return out;
  }

  String _extractApiError(String body, int statusCode) {
    try {
      final json = jsonDecode(body);
      if (json is Map && json['error'] is Map) {
        final message = (json['error'] as Map)['message'];
        if (message != null) return 'Speech API error ($statusCode): $message';
      }
    } catch (_) {}
    final trimmed = body.trim();
    return 'Speech API error ($statusCode)'
        '${trimmed.isEmpty ? '' : ': ${trimmed.length > 240 ? trimmed.substring(0, 240) : trimmed}'}';
  }

  List<TranscriptSegment> _parseVerboseJson(Map<String, dynamic> json) {
    final words = <SubtitleWordTiming>[];
    final rawWords = json['words'];
    if (rawWords is List) {
      for (final w in rawWords) {
        if (w is! Map) continue;
        final word = (w['word'] ?? w['text'] ?? '').toString().trim();
        if (word.isEmpty) continue;
        final start = _secondsToUs(w['start']);
        final end = _secondsToUs(w['end']);
        if (end <= start) continue;
        words.add(SubtitleWordTiming(
          word: word,
          startOffsetUs: start,
          endOffsetUs: end,
        ));
      }
    }

    final result = <TranscriptSegment>[];
    final rawSegments = json['segments'];
    if (rawSegments is List) {
      for (final s in rawSegments) {
        if (s is! Map) continue;
        final text = (s['text'] ?? '').toString().trim();
        if (text.isEmpty) continue;
        final startUs = _secondsToUs(s['start']);
        final endUs = _secondsToUs(s['end']);
        if (endUs <= startUs) continue;
        final logProb = s['avg_logprob'];
        final confidence = logProb is num
            ? math.exp(logProb.toDouble()).clamp(0.05, 1.0)
            : 0.85;
        final segmentWords = words
            .where((w) =>
                w.startOffsetUs >= startUs - 40000 &&
                w.endOffsetUs <= endUs + 40000)
            .map((w) => SubtitleWordTiming(
                  word: w.word,
                  startOffsetUs: (w.startOffsetUs - startUs)
                      .clamp(0, endUs - startUs),
                  endOffsetUs: (w.endOffsetUs - startUs)
                      .clamp(0, endUs - startUs),
                ))
            .toList();
        result.add(TranscriptSegment(
          startUs: startUs,
          endUs: endUs,
          text: text,
          confidence: confidence,
          words: segmentWords,
        ));
      }
    }
    return result;
  }

  int _secondsToUs(Object? raw) {
    if (raw is num) return (raw.toDouble() * 1000000).round();
    return 0;
  }

  Future<SttResult> _transcribeLocalWhisper({
    required String filePath,
    required String language,
    String? explicitBinary,
    String? explicitModel,
    String? dataRoot,
    Duration timeout = const Duration(seconds: 60),
    AiCancellationToken? cancelToken,
  }) async {
    final binary = _locateWhisperBinary(explicitBinary, dataRoot);
    if (binary == null) {
      return const SttResult(
        error:
            'Local whisper.cpp was not found. Place whisper-cli.exe in the Vexumi data folder (whisper/whisper-cli.exe) and a ggml model in models/, or configure a cloud Whisper provider.',
      );
    }
    final model = _locateWhisperModel(explicitModel, dataRoot);
    if (model == null) {
      return const SttResult(
        error:
            'A whisper.cpp model (ggml-*.bin) was not found. Download a model and place it in the Vexumi models folder.',
      );
    }
    final tmpDir = await Directory.systemTemp.createTemp('vexumi_whisper_');
    final outBase = p.join(tmpDir.path, 'transcript');
    try {
      var inputForWhisper = filePath;
      final ext = p.extension(filePath).toLowerCase();
      if (ext != '.wav') {
        final wavOut = p.join(tmpDir.path, 'audio_16k.wav');
        final converted = await _tryExtract16kMonoWav(filePath, wavOut);
        if (converted) {
          inputForWhisper = wavOut;
        }
      }

      if (cancelToken != null && cancelToken.isCancelled) {
        return const SttResult(
          error: 'Local whisper.cpp cancelled',
          engineLabel: 'whisper.cpp',
        );
      }

      final proc = await Process.start(
        binary,
        [
          '-m',
          model,
          '-f',
          inputForWhisper,
          '-l',
          language == 'ru' ? 'ru' : 'en',
          '-oj',
          '-of',
          outBase,
          '-np',
        ],
      );
      cancelToken?.onCancel(() {
        try {
          proc.kill();
        } catch (_) {}
      });

      final stderrFuture = proc.stderr.transform(utf8.decoder).join();
      final exitCode = await proc.exitCode.timeout(
        timeout,
        onTimeout: () {
          proc.kill();
          throw TimeoutException('whisper.cpp timed out');
        },
      );
      final stderr = (await stderrFuture).trim();

      final jsonFile = File('$outBase.json');
      if (exitCode != 0 || !jsonFile.existsSync()) {
        return SttResult(
          error:
              'Local whisper.cpp failed (exit $exitCode)${stderr.isEmpty ? '' : ': ${stderr.length > 240 ? stderr.substring(0, 240) : stderr}'}',
          engineLabel: 'whisper.cpp',
        );
      }
      final decoded = jsonDecode(await jsonFile.readAsString());
      final rawSegments = _parseWhisperCppJson(decoded);
      if (rawSegments.isEmpty) {
        return const SttResult(
          error: 'whisper.cpp returned no speech segments',
          engineLabel: 'whisper.cpp',
        );
      }
      final formatted = postProcessAndWrapSubtitles(rawSegments);
      return SttResult(
        segments: formatted,
        engineLabel: 'whisper.cpp (${p.basename(model)})',
      );
    } catch (e) {
      return SttResult(
        error: 'Local whisper.cpp failed: $e',
        engineLabel: 'whisper.cpp',
      );
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<bool> _tryExtract16kMonoWav(String inputPath, String outputWav) async {
    try {
      final res = await Process.run(
        'ffmpeg',
        [
          '-y',
          '-i',
          inputPath,
          '-vn',
          '-acodec',
          'pcm_s16le',
          '-ar',
          '16000',
          '-ac',
          '1',
          outputWav,
        ],
      ).timeout(const Duration(seconds: 25));
      return res.exitCode == 0 && File(outputWav).existsSync();
    } catch (_) {
      return false;
    }
  }

  /// Post-processes raw ASR segments for clean subtitle display:
  ///  * Restores sentence-initial capitalization and terminal punctuation if
  ///    missing, without inventing or changing spoken words.
  ///  * Splits overly long segments into concise subtitle chunks (up to
  ///    [maxWordsPerSegment] words) and wraps lines cleanly at [maxCharsPerLine]
  ///    while preserving exact word-level karaoke timing offsets.
  static List<TranscriptSegment> postProcessAndWrapSubtitles(
    List<TranscriptSegment> rawSegments, {
    int maxCharsPerLine = 32,
    int maxWordsPerSegment = 7,
  }) {
    final out = <TranscriptSegment>[];
    for (final seg in rawSegments) {
      final rawText = seg.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (rawText.isEmpty || seg.endUs <= seg.startUs) continue;

      // Ensure word timings exist or synthesize proportional word timings from
      // the actual recognized words of this segment.
      var words = seg.words;
      if (words.isEmpty) {
        final tokens =
            rawText.split(' ').where((t) => t.trim().isNotEmpty).toList();
        if (tokens.isNotEmpty) {
          final totalChars =
              tokens.fold<int>(0, (sum, w) => sum + math.max(1, w.length));
          var cursorOffsetUs = 0;
          final segDurUs = seg.durationUs;
          final built = <SubtitleWordTiming>[];
          for (var i = 0; i < tokens.length; i++) {
            final w = tokens[i];
            final wordDur = i == tokens.length - 1
                ? (segDurUs - cursorOffsetUs)
                : ((segDurUs * math.max(1, w.length)) ~/ totalChars);
            final endOffset = (cursorOffsetUs + math.max(40000, wordDur))
                .clamp(0, segDurUs)
                .toInt();
            built.add(SubtitleWordTiming(
              word: w,
              startOffsetUs: cursorOffsetUs,
              endOffsetUs: math.max(cursorOffsetUs + 20000, endOffset),
            ));
            cursorOffsetUs = endOffset;
          }
          words = built;
        }
      }

      final parentIsQuestion = _startsWithQuestionWord(rawText);

      if (words.length <= maxWordsPerSegment &&
          rawText.length <= maxCharsPerLine * 2) {
        final polished = _polishCaptionText(
          words.isNotEmpty ? words.map((w) => w.word).join(' ') : rawText,
          maxCharsPerLine: maxCharsPerLine,
          isInitial: true,
          isTerminal: true,
          parentIsQuestion: parentIsQuestion,
        );
        final adjustedWords = _syncWordsWithPolishedText(words, polished);
        out.add(TranscriptSegment(
          startUs: seg.startUs,
          endUs: seg.endUs,
          text: polished,
          confidence: seg.confidence,
          words: adjustedWords,
        ));
      } else {
        // Split into smaller readable chunks preserving word timings.
        for (var i = 0; i < words.length; i += maxWordsPerSegment) {
          final endIdx = math.min(i + maxWordsPerSegment, words.length);
          final chunk = words.sublist(i, endIdx);
          if (chunk.isEmpty) continue;
          final chunkStartUs = seg.startUs + chunk.first.startOffsetUs;
          final chunkEndUs = math.max(
              chunkStartUs + 250000, seg.startUs + chunk.last.endOffsetUs);
          final rebasedWords = chunk
              .map((w) => SubtitleWordTiming(
                    word: w.word,
                    startOffsetUs: math.max(
                        0, (seg.startUs + w.startOffsetUs) - chunkStartUs),
                    endOffsetUs: math.max(
                      40000,
                      (seg.startUs + w.endOffsetUs) - chunkStartUs,
                    ),
                  ))
              .toList();
          final chunkRawText = rebasedWords.map((w) => w.word).join(' ');
          final polished = _polishCaptionText(
            chunkRawText,
            maxCharsPerLine: maxCharsPerLine,
            isInitial: i == 0,
            isTerminal: endIdx == words.length,
            parentIsQuestion: parentIsQuestion,
          );
          final adjustedWords =
              _syncWordsWithPolishedText(rebasedWords, polished);
          out.add(TranscriptSegment(
            startUs: chunkStartUs,
            endUs: math.min(seg.endUs, chunkEndUs),
            text: polished,
            confidence: seg.confidence,
            words: adjustedWords,
          ));
        }
      }
    }
    return out;
  }

  static bool _startsWithQuestionWord(String text) {
    final lower = text.trim().toLowerCase();
    return lower.startsWith('что ') ||
        lower.startsWith('как ') ||
        lower.startsWith('где ') ||
        lower.startsWith('почему ') ||
        lower.startsWith('зачем ') ||
        lower.startsWith('когда ') ||
        lower.startsWith('кто ') ||
        lower.startsWith('what ') ||
        lower.startsWith('how ') ||
        lower.startsWith('why ') ||
        lower.startsWith('where ') ||
        lower.startsWith('when ') ||
        lower.startsWith('who ');
  }

  static String _polishCaptionText(
    String raw, {
    required int maxCharsPerLine,
    required bool isInitial,
    required bool isTerminal,
    required bool parentIsQuestion,
  }) {
    var clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return clean;
    // Capitalize first letter if initial chunk of a sentence
    if (isInitial) {
      final first = clean[0];
      if (first.toUpperCase() != first) {
        clean = '${first.toUpperCase()}${clean.substring(1)}';
      }
    }
    // Restore basic terminal punctuation if completely unpunctuated
    final lastChar = clean[clean.length - 1];
    const terminalPunct = {'.', '!', '?', '…', ',', ';', ':', '-', '—'};
    if (isTerminal && !terminalPunct.contains(lastChar)) {
      if (parentIsQuestion || _startsWithQuestionWord(clean)) {
        clean = '$clean?';
      }
    }
    return wrapSubtitleLines(clean, maxCharsPerLine: maxCharsPerLine);
  }

  /// Wraps a subtitle string into at most 2 balanced lines if its length exceeds
  /// [maxCharsPerLine].
  static String wrapSubtitleLines(
    String text, {
    int maxCharsPerLine = 32,
  }) {
    final singleLine = text.replaceAll('\n', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.length <= maxCharsPerLine || !singleLine.contains(' ')) {
      return singleLine;
    }
    final mid = singleLine.length ~/ 2;
    var bestSplit = -1;
    var bestDist = singleLine.length;
    for (var i = 0; i < singleLine.length; i++) {
      if (singleLine[i] == ' ') {
        final dist = (i - mid).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestSplit = i;
        }
      }
    }
    if (bestSplit <= 0 || bestSplit >= singleLine.length - 1) {
      return singleLine;
    }
    final line1 = singleLine.substring(0, bestSplit).trim();
    final line2 = singleLine.substring(bestSplit + 1).trim();
    return '$line1\n$line2';
  }

  static List<SubtitleWordTiming> _syncWordsWithPolishedText(
    List<SubtitleWordTiming> originalWords,
    String polishedText,
  ) {
    if (originalWords.isEmpty) return originalWords;
    final tokens = polishedText
        .replaceAll('\n', ' ')
        .split(' ')
        .where((t) => t.trim().isNotEmpty)
        .toList();
    if (tokens.length != originalWords.length) return originalWords;
    return [
      for (var i = 0; i < originalWords.length; i++)
        SubtitleWordTiming(
          word: tokens[i],
          startOffsetUs: originalWords[i].startOffsetUs,
          endOffsetUs: originalWords[i].endOffsetUs,
        ),
    ];
  }

  List<TranscriptSegment> _parseWhisperCppJson(Object? decoded) {
    final segments = <TranscriptSegment>[];
    if (decoded is! Map) return segments;
    final transcription = decoded['transcription'];
    if (transcription is! List) return segments;
    for (final item in transcription) {
      if (item is! Map) continue;
      final text = (item['text'] ?? '').toString().trim();
      if (text.isEmpty) continue;
      final offsets = item['offsets'];
      if (offsets is! Map) continue;
      final startMs = (offsets['from'] as num?)?.toInt() ?? 0;
      final endMs = (offsets['to'] as num?)?.toInt() ?? 0;
      if (endMs <= startMs) continue;
      final words = <SubtitleWordTiming>[];
      final tokens = item['tokens'];
      if (tokens is List) {
        final buffer = StringBuffer();
        int? wordStartMs;
        int? wordEndMs;
        void flush() {
          final word = buffer.toString().trim();
          if (word.isNotEmpty && wordStartMs != null && wordEndMs != null) {
            words.add(SubtitleWordTiming(
              word: word,
              startOffsetUs: (wordStartMs! - startMs) * 1000,
              endOffsetUs: (wordEndMs! - startMs) * 1000,
            ));
          }
          buffer.clear();
          wordStartMs = null;
          wordEndMs = null;
        }

        for (final tok in tokens) {
          if (tok is! Map) continue;
          final tokenText = (tok['text'] ?? '').toString();
          final tokOffsets = tok['offsets'];
          if (tokOffsets is Map) {
            wordStartMs ??= (tokOffsets['from'] as num?)?.toInt();
            wordEndMs = (tokOffsets['to'] as num?)?.toInt();
          }
          if (tokenText.startsWith(' ')) flush();
          buffer.write(tokenText);
        }
        flush();
      }
      segments.add(TranscriptSegment(
        startUs: startMs * 1000,
        endUs: endMs * 1000,
        text: text,
        confidence: 0.85,
        words: words,
      ));
    }
    return segments;
  }

  String? _locateWhisperBinary(String? explicit, String? dataRoot) {
    final candidates = <String>[];
    if (explicit != null && explicit.trim().isNotEmpty) {
      candidates.add(explicit.trim());
    }
    final root = dataRoot ?? _dataRoot();
    if (root != null) {
      candidates.addAll([
        p.join(root, 'whisper', 'whisper-cli.exe'),
        p.join(root, 'whisper', 'main.exe'),
        p.join(root, 'models', 'whisper-cli.exe'),
        p.join(root, 'whisper-cli.exe'),
      ]);
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    candidates.addAll([
      p.join(exeDir, 'whisper-cli.exe'),
      p.join(exeDir, 'whisper', 'whisper-cli.exe'),
    ]);
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    // PATH lookup (Windows `where`, Unix `which`) so an installed CLI is
    // used, while a missing binary produces the explicit "not found" notice.
    try {
      final lookup = Platform.isWindows ? 'where' : 'which';
      final result = Process.runSync(lookup, ['whisper-cli']);
      if (result.exitCode == 0) {
        final first = (result.stdout ?? '')
            .toString()
            .split(RegExp(r'\r?\n'))
            .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '')
            .trim();
        if (first.isNotEmpty && File(first).existsSync()) return first;
      }
    } catch (_) {}
    return null;
  }

  String? _locateWhisperModel(String? explicit, String? dataRoot) {
    if (explicit != null && File(explicit).existsSync()) return explicit;
    final root = dataRoot ?? _dataRoot();
    final dirs = <String>[
      if (root != null) p.join(root, 'models'),
      if (root != null) p.join(root, 'whisper'),
      p.join(p.dirname(Platform.resolvedExecutable), 'models'),
    ];
    for (final dir in dirs) {
      if (!Directory(dir).existsSync()) continue;
      final files = Directory(dir)
          .listSync()
          .whereType<File>()
          .where((f) =>
              f.path.toLowerCase().endsWith('.bin') &&
              p.basename(f.path).toLowerCase().startsWith('ggml'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      if (files.isNotEmpty) return files.first.path;
    }
    return null;
  }

  String? _dataRoot() {
    // Matches SqliteCacheService layout: <application support>/vexumi_data.
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'vexumi_data'),
      p.join(Directory.current.path, 'vexumi_data'),
    ];
    for (final c in candidates) {
      if (Directory(c).existsSync()) return c;
    }
    return null;
  }

  String _mimeFor(String path) {
    final ext = p.extension(path).toLowerCase();
    return switch (ext) {
      '.wav' => 'audio/wav',
      '.mp3' => 'audio/mpeg',
      '.m4a' => 'audio/mp4',
      '.flac' => 'audio/flac',
      '.ogg' => 'audio/ogg',
      '.webm' => 'audio/webm',
      _ => 'application/octet-stream',
    };
  }
}
