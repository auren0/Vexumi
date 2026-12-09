import 'package:flutter/foundation.dart';
import '../domain/models/effects.dart';

enum AiProviderKind {
  localEngine('local_engine', 'Vexumi Local (offline DSP, rule-based)'),
  openAiCompatible('openai', 'OpenAI / Whisper API'),
  gemini('gemini', 'Google Gemini API'),
  ollamaLocal('ollama', 'Ollama (Local LLM)');

  const AiProviderKind(this.storageKey, this.displayName);
  final String storageKey;
  final String displayName;

  static AiProviderKind fromStorage(String? raw) {
    for (final k in AiProviderKind.values) {
      if (k.storageKey == raw || k.name == raw) return k;
    }
    return AiProviderKind.localEngine;
  }
}

enum AutoEditStyle {
  dynamicCut,
  calmNarrative,
  gamingHighlight,
  podcastClean,
}

enum TargetAspectPreset {
  landscape16x9('16:9', 1920, 1080),
  vertical9x16('9:16', 1080, 1920),
  square1x1('1:1', 1080, 1080);

  const TargetAspectPreset(this.label, this.width, this.height);
  final String label;
  final int width;
  final int height;
}

enum ReframeLayoutTemplate {
  gameOnly,
  gameWithWebcam,
  verticalSplitScreen,
  autoTrackSubject,
  pipCorner,
}

enum HighlightFocus {
  all,
  funny,
  gaming,
  emotional,
  narrative,
}

enum SubtitleStylePreset {
  shortsKaraokeCyan,
  streamerYellowPop,
  cleanCinema,
  neonAccent,
  minimalOutline;

  String label(bool isRu) => switch (this) {
        SubtitleStylePreset.shortsKaraokeCyan =>
          isRu ? 'Shorts Караоке (Циан)' : 'Shorts Karaoke (Cyan)',
        SubtitleStylePreset.streamerYellowPop =>
          isRu ? 'Стримерский Жёлтый (Pop)' : 'Streamer Yellow (Pop)',
        SubtitleStylePreset.cleanCinema =>
          isRu ? 'Чистое Кино (Fade)' : 'Clean Cinema (Fade)',
        SubtitleStylePreset.neonAccent =>
          isRu ? 'Неоновый Акцент (Караоке)' : 'Neon Accent (Karaoke)',
        SubtitleStylePreset.minimalOutline =>
          isRu ? 'Минималистичный контур (Slide)' : 'Minimal Outline (Slide)',
      };

  ClipTextData buildClipTextData({
    required String content,
    required TargetAspectPreset aspect,
    required List<SubtitleWordTiming> wordTimings,
    bool? overrideWordHighlight,
    TextAnimationPreset? overrideAnimation,
  }) {
    final isVertical = aspect == TargetAspectPreset.vertical9x16;
    final hasTimings = wordTimings.isNotEmpty;
    return switch (this) {
      SubtitleStylePreset.shortsKaraokeCyan => ClipTextData(
          content: content,
          fontFamily: 'Segoe UI',
          fontSize: isVertical ? 54.0 : 46.0,
          colorArgb: 0xFFFFFFFF,
          shadowEnabled: true,
          shadowColorArgb: 0xDD000000,
          shadowOffsetX: 2.0,
          shadowOffsetY: 3.0,
          strokeEnabled: true,
          strokeColorArgb: 0xFF000000,
          strokeWidth: 3.0,
          animation: overrideAnimation ??
              ((overrideWordHighlight ?? true) && hasTimings
                  ? TextAnimationPreset.wordHighlight
                  : TextAnimationPreset.popUp),
          highlightColorArgb: 0xFF00E5FF,
          wordTimings: wordTimings,
        ),
      SubtitleStylePreset.streamerYellowPop => ClipTextData(
          content: content,
          fontFamily: 'Segoe UI',
          fontSize: isVertical ? 56.0 : 48.0,
          colorArgb: 0xFFFFE600,
          shadowEnabled: true,
          shadowColorArgb: 0xEE000000,
          shadowOffsetX: 2.5,
          shadowOffsetY: 3.5,
          strokeEnabled: true,
          strokeColorArgb: 0xFF000000,
          strokeWidth: 3.2,
          animation: overrideAnimation ??
              ((overrideWordHighlight ?? true) && hasTimings
                  ? TextAnimationPreset.wordHighlight
                  : TextAnimationPreset.popUp),
          highlightColorArgb: 0xFFFFFFFF,
          wordTimings: wordTimings,
        ),
      SubtitleStylePreset.cleanCinema => ClipTextData(
          content: content,
          fontFamily: 'Segoe UI',
          fontSize: isVertical ? 48.0 : 42.0,
          colorArgb: 0xFFF8FAFC,
          shadowEnabled: true,
          shadowColorArgb: 0xCC000000,
          shadowOffsetX: 1.5,
          shadowOffsetY: 2.5,
          strokeEnabled: true,
          strokeColorArgb: 0xFF0B0F19,
          strokeWidth: 1.8,
          animation: overrideAnimation ??
              ((overrideWordHighlight ?? false) && hasTimings
                  ? TextAnimationPreset.wordHighlight
                  : TextAnimationPreset.fadeIn),
          highlightColorArgb: 0xFF38BDF8,
          wordTimings: wordTimings,
        ),
      SubtitleStylePreset.neonAccent => ClipTextData(
          content: content,
          fontFamily: 'Segoe UI',
          fontSize: isVertical ? 54.0 : 46.0,
          colorArgb: 0xFFFFFFFF,
          shadowEnabled: true,
          shadowColorArgb: 0xDD1A0526,
          shadowOffsetX: 2.0,
          shadowOffsetY: 3.0,
          strokeEnabled: true,
          strokeColorArgb: 0xFF11071A,
          strokeWidth: 2.8,
          animation: overrideAnimation ??
              ((overrideWordHighlight ?? true) && hasTimings
                  ? TextAnimationPreset.wordHighlight
                  : TextAnimationPreset.popUp),
          highlightColorArgb: 0xFFFF2E93,
          wordTimings: wordTimings,
        ),
      SubtitleStylePreset.minimalOutline => ClipTextData(
          content: content,
          fontFamily: 'Segoe UI',
          fontSize: isVertical ? 50.0 : 44.0,
          colorArgb: 0xFFFFFFFF,
          shadowEnabled: false,
          strokeEnabled: true,
          strokeColorArgb: 0xFF000000,
          strokeWidth: 2.2,
          animation: overrideAnimation ??
              ((overrideWordHighlight ?? false) && hasTimings
                  ? TextAnimationPreset.wordHighlight
                  : TextAnimationPreset.slideUp),
          highlightColorArgb: 0xFF22D3EE,
          wordTimings: wordTimings,
        ),
    };
  }
}

enum WebcamSourceRegionPreset {
  separateAssetOnly,
  topLeft,
  topRight,
  bottomLeft,
  bottomRight,
  custom;

  String label(bool isRu) => switch (this) {
        WebcamSourceRegionPreset.separateAssetOnly => isRu
            ? 'Только отдельный видеофайл камеры'
            : 'Separate webcam video asset only',
        WebcamSourceRegionPreset.topLeft => isRu
            ? 'Из одного кадра: Верхний левый угол'
            : 'Single-frame crop: Top-Left corner',
        WebcamSourceRegionPreset.topRight => isRu
            ? 'Из одного кадра: Верхний правый угол'
            : 'Single-frame crop: Top-Right corner',
        WebcamSourceRegionPreset.bottomLeft => isRu
            ? 'Из одного кадра: Нижний левый угол'
            : 'Single-frame crop: Bottom-Left corner',
        WebcamSourceRegionPreset.bottomRight => isRu
            ? 'Из одного кадра: Нижний правый угол'
            : 'Single-frame crop: Bottom-Right corner',
        WebcamSourceRegionPreset.custom => isRu
            ? 'Из одного кадра: Ручная область (Custom)'
            : 'Single-frame crop: Custom region',
      };

  ClipCrop defaultCrop() => switch (this) {
        WebcamSourceRegionPreset.topLeft =>
          const ClipCrop(left: 0.0, top: 0.0, right: 0.72, bottom: 0.68),
        WebcamSourceRegionPreset.topRight =>
          const ClipCrop(left: 0.72, top: 0.0, right: 0.0, bottom: 0.68),
        WebcamSourceRegionPreset.bottomLeft =>
          const ClipCrop(left: 0.0, top: 0.68, right: 0.72, bottom: 0.0),
        WebcamSourceRegionPreset.bottomRight =>
          const ClipCrop(left: 0.72, top: 0.68, right: 0.0, bottom: 0.0),
        _ => const ClipCrop(left: 0.72, top: 0.0, right: 0.0, bottom: 0.68),
      };
}

enum WebcamPlacementPreset {
  topSplit,
  bottomSplit,
  pipTopRight,
  pipTopLeft,
  pipBottomRight;

  String label(bool isRu) => switch (this) {
        WebcamPlacementPreset.topSplit =>
          isRu ? 'Сверху (Вертикальный сплит)' : 'Top (Vertical Split)',
        WebcamPlacementPreset.bottomSplit =>
          isRu ? 'Снизу (Вертикальный сплит)' : 'Bottom (Vertical Split)',
        WebcamPlacementPreset.pipTopRight =>
          isRu ? 'PiP: Правый верхний угол' : 'PiP: Top-Right Corner',
        WebcamPlacementPreset.pipTopLeft =>
          isRu ? 'PiP: Левый верхний угол' : 'PiP: Top-Left Corner',
        WebcamPlacementPreset.pipBottomRight =>
          isRu ? 'PiP: Правый нижний угол' : 'PiP: Bottom-Right Corner',
      };
}

@immutable
class WebcamRegionConfig {
  const WebcamRegionConfig({
    this.sourcePreset = WebcamSourceRegionPreset.topRight,
    this.placementPreset = WebcamPlacementPreset.topSplit,
    this.customCrop =
        const ClipCrop(left: 0.72, top: 0.0, right: 0.0, bottom: 0.68),
    this.allowSingleSourceExtraction = true,
    this.webcamScale = 0.95,
  });

  final WebcamSourceRegionPreset sourcePreset;
  final WebcamPlacementPreset placementPreset;
  final ClipCrop customCrop;
  final bool allowSingleSourceExtraction;
  final double webcamScale;

  ClipCrop get effectiveSourceCrop =>
      sourcePreset == WebcamSourceRegionPreset.custom
          ? customCrop
          : sourcePreset.defaultCrop();

  WebcamRegionConfig copyWith({
    WebcamSourceRegionPreset? sourcePreset,
    WebcamPlacementPreset? placementPreset,
    ClipCrop? customCrop,
    bool? allowSingleSourceExtraction,
    double? webcamScale,
  }) {
    return WebcamRegionConfig(
      sourcePreset: sourcePreset ?? this.sourcePreset,
      placementPreset: placementPreset ?? this.placementPreset,
      customCrop: customCrop ?? this.customCrop,
      allowSingleSourceExtraction:
          allowSingleSourceExtraction ?? this.allowSingleSourceExtraction,
      webcamScale: webcamScale ?? this.webcamScale,
    );
  }
}

@immutable
class TranscriptSegment {
  const TranscriptSegment({
    required this.startUs,
    required this.endUs,
    required this.text,
    required this.confidence,
    this.words = const [],
  });

  final int startUs;
  final int endUs;
  final String text;
  final double confidence;
  final List<SubtitleWordTiming> words;

  int get durationUs => endUs - startUs;

  Map<String, dynamic> toJson() => {
        'startUs': startUs,
        'endUs': endUs,
        'text': text,
        'confidence': confidence,
        'words': words.map((w) => w.toJson()).toList(),
      };

  factory TranscriptSegment.fromJson(Map<String, dynamic> json) {
    final rawWords = json['words'];
    final parsedWords = <SubtitleWordTiming>[];
    if (rawWords is List) {
      for (final item in rawWords) {
        if (item is Map<String, dynamic>) {
          parsedWords.add(SubtitleWordTiming.fromJson(item));
        }
      }
    }
    return TranscriptSegment(
      startUs: (json['startUs'] as int?) ?? 0,
      endUs: (json['endUs'] as int?) ?? 1000000,
      text: json['text'] as String? ?? '',
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0.9,
      words: parsedWords,
    );
  }
}

@immutable
class SceneSegmentInfo {
  const SceneSegmentInfo({
    required this.startUs,
    required this.endUs,
    required this.visualChangeScore,
    required this.motionScore,
  });

  final int startUs;
  final int endUs;
  final double visualChangeScore;
  final double motionScore;

  Map<String, dynamic> toJson() => {
        'startUs': startUs,
        'endUs': endUs,
        'visualChangeScore': visualChangeScore,
        'motionScore': motionScore,
      };

  factory SceneSegmentInfo.fromJson(Map<String, dynamic> json) {
    return SceneSegmentInfo(
      startUs: (json['startUs'] as int?) ?? 0,
      endUs: (json['endUs'] as int?) ?? 0,
      visualChangeScore:
          (json['visualChangeScore'] as num?)?.toDouble() ?? 0.5,
      motionScore: (json['motionScore'] as num?)?.toDouble() ?? 0.5,
    );
  }
}

@immutable
class PauseInterval {
  const PauseInterval({
    required this.startUs,
    required this.endUs,
  });

  final int startUs;
  final int endUs;
  int get durationUs => endUs - startUs;
}

@immutable
class HighlightMoment {
  const HighlightMoment({
    required this.id,
    required this.startUs,
    required this.endUs,
    required this.confidence,
    required this.shortSuitability,
    required this.titleRu,
    required this.titleEn,
    required this.reasonRu,
    required this.reasonEn,
    this.transcriptExcerpt = '',
    this.thumbnailPath,
  });

  final String id;
  final int startUs;
  final int endUs;
  final double confidence;
  final double shortSuitability;
  final String titleRu;
  final String titleEn;
  final String reasonRu;
  final String reasonEn;
  final String transcriptExcerpt;
  final String? thumbnailPath;

  int get durationUs => endUs - startUs;

  Map<String, dynamic> toJson() => {
        'id': id,
        'startUs': startUs,
        'endUs': endUs,
        'confidence': confidence,
        'shortSuitability': shortSuitability,
        'titleRu': titleRu,
        'titleEn': titleEn,
        'reasonRu': reasonRu,
        'reasonEn': reasonEn,
        'transcriptExcerpt': transcriptExcerpt,
        'thumbnailPath': thumbnailPath,
      };

  factory HighlightMoment.fromJson(Map<String, dynamic> json) {
    return HighlightMoment(
      id: json['id'] as String? ?? 'hl',
      startUs: (json['startUs'] as int?) ?? 0,
      endUs: (json['endUs'] as int?) ?? 5000000,
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0.85,
      shortSuitability:
          (json['shortSuitability'] as num?)?.toDouble() ?? 0.85,
      titleRu: json['titleRu'] as String? ?? 'Яркий момент',
      titleEn: json['titleEn'] as String? ?? 'Highlight Moment',
      reasonRu: json['reasonRu'] as String? ?? '',
      reasonEn: json['reasonEn'] as String? ?? '',
      transcriptExcerpt: json['transcriptExcerpt'] as String? ?? '',
      thumbnailPath: json['thumbnailPath'] as String?,
    );
  }
}

@immutable
class VideoAnalysisReport {
  const VideoAnalysisReport({
    required this.filePath,
    required this.durationUs,
    required this.transcript,
    required this.scenes,
    required this.pauses,
    required this.highlights,
    required this.averageEnergy,
    required this.isCalmSpeech,
  });

  final String filePath;
  final int durationUs;
  final List<TranscriptSegment> transcript;
  final List<SceneSegmentInfo> scenes;
  final List<PauseInterval> pauses;
  final List<HighlightMoment> highlights;
  final double averageEnergy;
  final bool isCalmSpeech;
}

@immutable
class AutoClipCandidate {
  const AutoClipCandidate({
    required this.highlight,
    required this.selected,
    required this.durationUs,
  });

  final HighlightMoment highlight;
  final bool selected;
  final int durationUs;

  AutoClipCandidate copyWith({
    HighlightMoment? highlight,
    bool? selected,
    int? durationUs,
  }) {
    return AutoClipCandidate(
      highlight: highlight ?? this.highlight,
      selected: selected ?? this.selected,
      durationUs: durationUs ?? this.durationUs,
    );
  }
}

@immutable
class AutoClipConfig {
  const AutoClipConfig({
    this.targetClipCount = 3,
    this.preferredDurationSec = 15,
    this.aspectPreset = TargetAspectPreset.vertical9x16,
    this.style = AutoEditStyle.dynamicCut,
    this.highlightFocus = HighlightFocus.all,
    this.subtitleLanguage = 'ru',
    this.generateSubtitles = true,
    this.subtitleStylePreset = SubtitleStylePreset.shortsKaraokeCyan,
    this.addBackgroundMusic = true,
    this.applyEffects = true,
    this.removeLongPauses = true,
    this.includeWebcamOverlay = false,
  });

  final int targetClipCount;
  final int preferredDurationSec;
  final TargetAspectPreset aspectPreset;
  final AutoEditStyle style;
  final HighlightFocus highlightFocus;
  final String subtitleLanguage;
  final bool generateSubtitles;
  final SubtitleStylePreset subtitleStylePreset;
  final bool addBackgroundMusic;
  final bool applyEffects;
  final bool removeLongPauses;
  final bool includeWebcamOverlay;

  AutoClipConfig copyWith({
    int? targetClipCount,
    int? preferredDurationSec,
    TargetAspectPreset? aspectPreset,
    AutoEditStyle? style,
    HighlightFocus? highlightFocus,
    String? subtitleLanguage,
    bool? generateSubtitles,
    SubtitleStylePreset? subtitleStylePreset,
    bool? addBackgroundMusic,
    bool? applyEffects,
    bool? removeLongPauses,
    bool? includeWebcamOverlay,
  }) {
    return AutoClipConfig(
      targetClipCount: targetClipCount ?? this.targetClipCount,
      preferredDurationSec: preferredDurationSec ?? this.preferredDurationSec,
      aspectPreset: aspectPreset ?? this.aspectPreset,
      style: style ?? this.style,
      highlightFocus: highlightFocus ?? this.highlightFocus,
      subtitleLanguage: subtitleLanguage ?? this.subtitleLanguage,
      generateSubtitles: generateSubtitles ?? this.generateSubtitles,
      subtitleStylePreset: subtitleStylePreset ?? this.subtitleStylePreset,
      addBackgroundMusic: addBackgroundMusic ?? this.addBackgroundMusic,
      applyEffects: applyEffects ?? this.applyEffects,
      removeLongPauses: removeLongPauses ?? this.removeLongPauses,
      includeWebcamOverlay: includeWebcamOverlay ?? this.includeWebcamOverlay,
    );
  }
}

@immutable
class LicensedMusicTrack {
  const LicensedMusicTrack({
    required this.id,
    required this.titleRu,
    required this.titleEn,
    required this.mood,
    required this.bpm,
    required this.licenseName,
    required this.licenseDetails,
    required this.baseFreqHz,
  });

  final String id;
  final String titleRu;
  final String titleEn;
  final String mood;
  final int bpm;
  final String licenseName;
  final String licenseDetails;
  final double baseFreqHz;
}

enum AiJobStatus {
  queued,
  running,
  completed,
  cancelled,
  failed,
}

@immutable
class AiJob {
  const AiJob({
    required this.id,
    required this.title,
    required this.status,
    this.progress = 0.0,
    this.errorMessage,
    this.resultSummary,
    this.canResume = false,
  });

  final String id;
  final String title;
  final AiJobStatus status;
  final double progress;
  final String? errorMessage;
  final String? resultSummary;
  final bool canResume;

  AiJob copyWith({
    AiJobStatus? status,
    double? progress,
    String? errorMessage,
    String? resultSummary,
    bool? canResume,
  }) {
    return AiJob(
      id: id,
      title: title,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      errorMessage: errorMessage ?? this.errorMessage,
      resultSummary: resultSummary ?? this.resultSummary,
      canResume: canResume ?? this.canResume,
    );
  }
}

@immutable
class AiActionPlan {
  const AiActionPlan({
    required this.prompt,
    required this.summaryRu,
    required this.summaryEn,
    required this.stepsRu,
    required this.stepsEn,
    required this.operationKind,
    this.parameters = const {},
    this.availabilityWarningsRu = const [],
    this.availabilityWarningsEn = const [],
  });

  final String prompt;
  final String summaryRu;
  final String summaryEn;
  final List<String> stepsRu;
  final List<String> stepsEn;
  final String operationKind;
  final Map<String, dynamic> parameters;
  final List<String> availabilityWarningsRu;
  final List<String> availabilityWarningsEn;
}

/// Cooperative cancellation token for AI provider and STT requests.
class AiCancellationToken {
  bool _isCancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _isCancelled;

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    for (final cb in List<void Function()>.from(_listeners)) {
      try {
        cb();
      } catch (_) {}
    }
    _listeners.clear();
  }

  void onCancel(void Function() listener) {
    if (_isCancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }
}

enum AiProviderHealthState {
  unconfigured,
  checking,
  ready,
  consentRequired,
  budgetExceeded,
  error,
}

@immutable
class AiProviderHealthStatus {
  const AiProviderHealthStatus({
    this.state = AiProviderHealthState.unconfigured,
    this.messageRu = 'Не проверено',
    this.messageEn = 'Not checked',
    this.availableModels = const [],
    this.selectedModelAvailable = false,
    this.latencyMs = 0,
  });

  final AiProviderHealthState state;
  final String messageRu;
  final String messageEn;
  final List<String> availableModels;
  final bool selectedModelAvailable;
  final int latencyMs;

  bool get isReady => state == AiProviderHealthState.ready;
}

@immutable
class AiQualityMetricsReport {
  const AiQualityMetricsReport({
    required this.transcriptionAccuracy,
    required this.boundaryQualityScore,
    required this.duplicateHighlightCount,
    required this.subtitleAlignmentOffsetMs,
    required this.webcamLayoutAccuracy,
    required this.previewExportMatch,
    required this.processingTimeMs,
    required this.memoryDeltaBytes,
    required this.estimatedCostUsd,
    required this.summaryLog,
  });

  /// [0..1] word accuracy vs ground truth or word-timing coverage score.
  final double transcriptionAccuracy;

  /// [0..1] fraction of clip cut points that do not intersect spoken words.
  final double boundaryQualityScore;

  /// Number of selected highlight clips overlapping each other (IoU > 0.25).
  final int duplicateHighlightCount;

  /// Mean absolute timing offset in ms between speech words and subtitle words.
  final double subtitleAlignmentOffsetMs;

  /// [0..1] IoU / accuracy of webcam region crop and target overlay placement.
  final double webcamLayoutAccuracy;

  /// Whether preview and export pipelines use identical clip/text parameters.
  final bool previewExportMatch;

  final int processingTimeMs;
  final int memoryDeltaBytes;
  final double estimatedCostUsd;
  final String summaryLog;
}
