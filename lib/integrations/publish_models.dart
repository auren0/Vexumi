import 'dart:convert';

import 'verified_publish_media.dart';
import 'publish_transfer.dart';

enum PublishDestination {
  youtubeVideo,
  youtubeShorts,
  tiktok,
  instagramReels,
  localFile;

  bool get isYouTube => this == youtubeVideo || this == youtubeShorts;
  bool get isLocalOnly => this == localFile || this == instagramReels;
}

enum PublishField {
  title,
  description,
  hashtags,
  tags,
  language,
  visibility,
  cover,
  category,
  instagramCoverOffset,
  instagramAiDisclosure,
}

enum PublishPreparation { unverified, verified, fileChanged, missing, invalid }

enum PublishAttemptOutcome { uploading, succeeded, failed }

enum PublishFileCompatibility { compatible, incompatible, needsReview }

enum PublishAccountReadiness {
  needsReview,
  authorizationRequired,
  unavailable,
  configurationRequired,
}

class PublishCapabilities {
  const PublishCapabilities(this.fields, {this.manual = false});

  final List<PublishField> fields;
  final bool manual;

  static PublishCapabilities forDestination(PublishDestination destination) =>
      switch (destination) {
        PublishDestination.youtubeVideo ||
        PublishDestination.youtubeShorts => const PublishCapabilities([
          PublishField.title,
          PublishField.description,
          PublishField.hashtags,
          PublishField.tags,
          PublishField.language,
          PublishField.visibility,
          PublishField.category,
          PublishField.cover,
        ]),
        PublishDestination.tiktok => const PublishCapabilities([
          PublishField.title,
          PublishField.description,
          PublishField.hashtags,
        ]),
        PublishDestination.instagramReels => const PublishCapabilities([
          PublishField.description,
          PublishField.hashtags,
          PublishField.instagramCoverOffset,
          PublishField.instagramAiDisclosure,
        ], manual: true),
        PublishDestination.localFile => const PublishCapabilities(
          PublishField.values,
          manual: true,
        ),
      };

  PublishFileCompatibility checkMedia(
    VerifiedPublishMedia? media,
    PublishPreparation preparation,
    PublishDestination destination,
  ) {
    if (preparation == PublishPreparation.invalid) {
      return PublishFileCompatibility.incompatible;
    }
    if (destination == PublishDestination.instagramReels) {
      return _checkInstagramMedia(media);
    }
    if (media == null ||
        media.videoCodec == null ||
        media.videoDurationUs == null) {
      return PublishFileCompatibility.needsReview;
    }
    if (!media.hasVideo || media.container != 'mp4') {
      return PublishFileCompatibility.incompatible;
    }
    if (destination == PublishDestination.tiktok) {
      // Published Content Posting API transfer limits. Account-specific
      // duration and permissions need creator_info.
      if (media.fpsNum == null || media.fpsDen == null) {
        return PublishFileCompatibility.needsReview;
      }
      final fps = media.fpsNum! / media.fpsDen!;
      if (!const {'h264', 'hevc', 'vp8', 'vp9'}.contains(media.videoCodec) ||
          fps < 23 ||
          fps > 60 ||
          media.width < 360 ||
          media.height < 360 ||
          media.width > 4096 ||
          media.height > 4096 ||
          media.fingerprint.size > 4000000000) {
        return PublishFileCompatibility.incompatible;
      }
    }
    if (destination == PublishDestination.youtubeShorts &&
        (media.displayWidth > media.displayHeight ||
            media.videoDurationUs! > 180000000)) {
      return PublishFileCompatibility.needsReview;
    }
    return PublishFileCompatibility.compatible;
  }

  static PublishFileCompatibility _checkInstagramMedia(
    VerifiedPublishMedia? media,
  ) {
    if (media == null) return PublishFileCompatibility.needsReview;
    final duration = media.videoDurationUs ?? media.containerDurationUs;
    final fpsNum = media.fpsNum;
    final fpsDen = media.fpsDen;
    final fps = fpsNum != null && fpsDen != null && fpsDen > 0
        ? fpsNum / fpsDen
        : null;
    if (!media.hasVideo ||
        media.container != 'mp4' ||
        media.width <= 0 ||
        media.height <= 0 ||
        media.width > 1920 ||
        !media.frameAspect.isFinite ||
        media.frameAspect < 0.01 ||
        media.frameAspect > 10 ||
        media.fingerprint.size <= 0 ||
        media.fingerprint.size > 300000000 ||
        (duration != null && (duration < 3000000 || duration > 900000000)) ||
        (fps != null && (fps < 23 || fps > 60)) ||
        (media.videoCodec != null &&
            !const {'h264', 'hevc'}.contains(media.videoCodec)) ||
        media.hasAudio &&
            (media.audioCodec != null && media.audioCodec != 'aac' ||
                media.sampleRate != null &&
                    (media.sampleRate! <= 0 || media.sampleRate! > 48000) ||
                media.channels != null &&
                    (media.channels! < 1 || media.channels! > 2))) {
      return PublishFileCompatibility.incompatible;
    }
    // The existing probe cannot establish GOP, field order, chroma, bitrates,
    // edit lists or fast-start layout. Meta validates them when processing.
    return PublishFileCompatibility.needsReview;
  }

  PublishAccountReadiness accountReadiness({
    required bool configured,
    required bool connected,
    bool? permitted,
  }) {
    if (manual || permitted == false) {
      return PublishAccountReadiness.unavailable;
    }
    if (!configured && !connected) {
      return PublishAccountReadiness.configurationRequired;
    }
    if (!connected) return PublishAccountReadiness.authorizationRequired;
    return PublishAccountReadiness.needsReview;
  }
}

List<String> normalizePublishHashtags(String text) {
  final unique = <String, String>{};
  for (final part in text.split(RegExp(r'[\s,;]+'))) {
    final tag = part.replaceFirst(RegExp(r'^#+'), '').trim();
    if (tag.isNotEmpty) unique.putIfAbsent(tag.toLowerCase(), () => '#$tag');
  }
  return unique.values.toList(growable: false);
}

String publishCaption(String text, List<String> hashtags) =>
    [text, hashtags.join(' ')].where((part) => part.isNotEmpty).join('\n\n');

class PublishMetadata {
  const PublishMetadata({this.common = const {}, this.overrides = const {}});

  final Map<PublishField, String> common;
  final Map<PublishDestination, Map<PublishField, String>> overrides;

  String? overrideFor(PublishDestination destination, PublishField field) =>
      overrides[destination]?[field];

  String value(PublishField field, [PublishDestination? destination]) =>
      (destination == null ? null : overrideFor(destination, field)) ??
      common[field] ??
      '';

  PublishMetadata withField(
    PublishField field,
    String? value, [
    PublishDestination? destination,
  ]) {
    if (destination == null) {
      return PublishMetadata(
        common: {...common, field: value ?? ''},
        overrides: overrides,
      );
    }
    final fields = {...?overrides[destination]};
    if (value == null) {
      fields.remove(field);
    } else {
      fields[field] = value;
    }
    return PublishMetadata(
      common: common,
      overrides: {...overrides, destination: fields},
    );
  }

  PublishJson toJson() => {
    'common': common.map((field, text) => MapEntry(field.name, text)),
    'overrides': overrides.map(
      (destination, fields) => MapEntry(
        destination.name,
        fields.map((field, text) => MapEntry(field.name, text)),
      ),
    ),
  };

  factory PublishMetadata.fromJson(PublishJson json) {
    Map<PublishField, String> fields(PublishJson input) => {
      for (final field in PublishField.values)
        if (input[field.name] case final String text) field: text,
    };
    final platforms = json['overrides'] as PublishJson? ?? {};
    return PublishMetadata(
      common: fields(json['common'] as PublishJson? ?? {}),
      overrides: {
        for (final destination in PublishDestination.values)
          if (platforms[destination.name] case final PublishJson metadata)
            destination: fields(metadata),
      },
    );
  }
}

class PublishAttempt {
  const PublishAttempt({
    required this.id,
    required this.destination,
    required this.startedAt,
    required this.outcome,
    this.completedAt,
    this.remoteId,
    this.containerId,
    this.permalink,
    this.draftId,
    this.accountId,
    this.fingerprint,
    this.confirmedMetadata = const {},
    this.operation,
    this.state,
    this.confirmedBytes = 0,
    this.updatedAt,
    this.remoteSessionCreated = false,
    this.history = const [],
  });

  final String id;
  final PublishDestination destination;
  final DateTime startedAt;
  final PublishAttemptOutcome outcome;
  final DateTime? completedAt;
  final String? remoteId;
  final String? containerId;
  final String? permalink;
  final String? draftId;
  final String? accountId;
  final PublishFileFingerprint? fingerprint;
  final Map<String, Object?> confirmedMetadata;
  final PublishOperation? operation;
  final PublishOperationState? state;
  final int confirmedBytes;
  final DateTime? updatedAt;
  final bool remoteSessionCreated;
  final List<PublishTransition> history;

  bool get blocksNewDelivery {
    if (operation == PublishOperation.instagramReels) {
      final publishing = history.any(
        (event) => event.state == PublishOperationState.publishing,
      );
      if (state == PublishOperationState.failed && !publishing) return false;
      if (containerId != null || publishing) return true;
    }
    return remoteSessionCreated ||
        remoteId != null ||
        confirmedBytes > 0 ||
        switch (state) {
          PublishOperationState.uploading ||
          PublishOperationState.creatingContainer ||
          PublishOperationState.processing ||
          PublishOperationState.readyToPublish ||
          PublishOperationState.publishing ||
          PublishOperationState.cancellationRequested ||
          PublishOperationState.reconciliationRequired ||
          PublishOperationState.published ||
          PublishOperationState.deliveredToPlatformDraft => true,
          _ => false,
        };
  }

  PublishAttempt advance(
    PublishOperationState next, {
    int? bytes,
    String? id,
    String? containerId,
    String? permalink,
    String? error,
    int? httpStatus,
    bool sessionCreated = false,
  }) {
    final now = DateTime.now().toUtc();
    return PublishAttempt(
      id: this.id,
      destination: destination,
      startedAt: startedAt,
      outcome: switch (next) {
        PublishOperationState.published ||
        PublishOperationState.deliveredToPlatformDraft =>
          PublishAttemptOutcome.succeeded,
        PublishOperationState.failed ||
        PublishOperationState.cancelled => PublishAttemptOutcome.failed,
        _ => PublishAttemptOutcome.uploading,
      },
      completedAt: switch (next) {
        PublishOperationState.published ||
        PublishOperationState.deliveredToPlatformDraft ||
        PublishOperationState.failed ||
        PublishOperationState.cancelled => now,
        _ => null,
      },
      remoteId: id ?? remoteId,
      containerId: containerId ?? this.containerId,
      permalink: permalink ?? this.permalink,
      draftId: draftId,
      accountId: accountId,
      fingerprint: fingerprint,
      confirmedMetadata: confirmedMetadata,
      operation: operation,
      state: next,
      confirmedBytes: bytes ?? confirmedBytes,
      updatedAt: now,
      remoteSessionCreated: remoteSessionCreated || sessionCreated,
      history: state == next && error == null
          ? history
          : [...history, PublishTransition(next, now, error, httpStatus)],
    );
  }

  PublishJson toJson() => {
    'schemaVersion': 1,
    'id': id,
    'destination': destination.name,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    'outcome': outcome.name,
    'remoteId': remoteId,
    if (containerId != null) 'containerId': containerId,
    if (permalink != null) 'permalink': permalink,
    'draftId': draftId,
    'accountId': accountId,
    'fingerprint': fingerprint?.toJson(),
    'confirmedMetadata': confirmedMetadata,
    'operation': operation?.name,
    'state': state?.name,
    'confirmedBytes': confirmedBytes,
    'remoteSessionCreated': remoteSessionCreated,
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
    'history': history.map((entry) => entry.toJson()).toList(),
  };

  factory PublishAttempt.fromJson(PublishJson json) {
    _checkSchema(json);
    return PublishAttempt(
      id: json['id'] as String,
      destination: PublishDestination.values.byName(
        json['destination'] as String,
      ),
      startedAt: DateTime.parse(json['startedAt'] as String),
      outcome: PublishAttemptOutcome.values.byName(json['outcome'] as String),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
      remoteId: json['remoteId'] as String?,
      containerId: json['containerId'] as String?,
      permalink: json['permalink'] as String?,
      draftId: json['draftId'] as String?,
      accountId: json['accountId'] as String?,
      fingerprint: switch (json['fingerprint']) {
        final PublishJson value => PublishFileFingerprint.fromJson(value),
        _ => null,
      },
      confirmedMetadata: Map.unmodifiable(
        json['confirmedMetadata'] as PublishJson? ?? {},
      ),
      operation: PublishOperation.values.asNameMap()[json['operation']],
      state: PublishOperationState.values.asNameMap()[json['state']],
      confirmedBytes: json['confirmedBytes'] as int? ?? 0,
      remoteSessionCreated: json['remoteSessionCreated'] as bool? ?? false,
      updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? ''),
      history: [
        for (final item in json['history'] as List? ?? [])
          PublishTransition.fromJson(item as PublishJson),
      ],
    );
  }
}

class PublishTransition {
  const PublishTransition(this.state, this.at, this.error, this.httpStatus);
  final PublishOperationState state;
  final DateTime at;
  final String? error;
  final int? httpStatus;

  PublishJson toJson() => {
    'state': state.name,
    'at': at.toUtc().toIso8601String(),
    'error': error,
    'http': httpStatus,
  };

  factory PublishTransition.fromJson(PublishJson json) => PublishTransition(
    PublishOperationState.values.byName(json['state'] as String),
    DateTime.parse(json['at'] as String),
    json['error'] as String?,
    json['http'] as int?,
  );
}

class PublishDraft {
  const PublishDraft({
    required this.id,
    required this.name,
    required this.sourceProjectId,
    required this.createdAt,
    required this.updatedAt,
    this.filePath = '',
    this.metadata = const PublishMetadata(),
    this.destinations = const {PublishDestination.localFile},
    this.accountIds = const {},
    this.preparation = PublishPreparation.unverified,
    this.media,
    this.attempts = const [],
  });

  final String id;
  final String name;
  final String sourceProjectId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String filePath;
  final PublishMetadata metadata;
  final Set<PublishDestination> destinations;
  final Map<PublishDestination, String> accountIds;
  final PublishPreparation preparation;
  final VerifiedPublishMedia? media;
  final List<PublishAttempt> attempts;

  PublishDraft copyWith({
    String? id,
    String? name,
    DateTime? createdAt,
    DateTime? updatedAt,
    String? filePath,
    PublishMetadata? metadata,
    Set<PublishDestination>? destinations,
    Map<PublishDestination, String>? accountIds,
    PublishPreparation? preparation,
    VerifiedPublishMedia? media,
    List<PublishAttempt>? attempts,
  }) => PublishDraft(
    id: id ?? this.id,
    name: name ?? this.name,
    sourceProjectId: sourceProjectId,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    filePath: filePath ?? this.filePath,
    metadata: metadata ?? this.metadata,
    destinations: destinations ?? this.destinations,
    accountIds: accountIds ?? this.accountIds,
    preparation: preparation ?? this.preparation,
    media: preparation != null && preparation != PublishPreparation.verified
        ? null
        : media ?? this.media,
    attempts: attempts ?? this.attempts,
  );

  PublishJson toJson() => {
    'schemaVersion': 1,
    'id': id,
    'name': name,
    'sourceProjectId': sourceProjectId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'filePath': filePath,
    'metadata': metadata.toJson(),
    'destinations': destinations.map((d) => d.name).toList(),
    'accountIds': accountIds.map((d, id) => MapEntry(d.name, id)),
    'preparation': preparation.name,
    'media': media?.toJson(),
    'attempts': attempts.map((attempt) => attempt.toJson()).toList(),
  };

  factory PublishDraft.fromJson(PublishJson json) {
    _checkSchema(json);
    final destinations = json['destinations'] as List;
    final accounts = json['accountIds'] as PublishJson? ?? {};
    return PublishDraft(
      id: json['id'] as String,
      name: json['name'] as String,
      sourceProjectId: json['sourceProjectId'] as String,
      filePath: json['filePath'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      updatedAt: DateTime.parse(json['updatedAt'] as String),
      metadata: PublishMetadata.fromJson(json['metadata'] as PublishJson),
      destinations: PublishDestination.values
          .where((d) => destinations.contains(d.name))
          .toSet(),
      accountIds: {
        for (final d in PublishDestination.values)
          if (accounts[d.name] case final String id) d: id,
      },
      preparation: PublishPreparation.values.byName(
        json['preparation'] as String,
      ),
      media: switch (json['media']) {
        final PublishJson media => VerifiedPublishMedia.fromJson(media),
        _ => null,
      },
      attempts: [
        for (final attempt in json['attempts'] as List? ?? const [])
          PublishAttempt.fromJson(attempt as PublishJson),
      ],
    );
  }
}

class MetadataTemplate {
  const MetadataTemplate({
    required this.id,
    required this.name,
    required this.metadata,
    required this.updatedAt,
  });
  final String id;
  final String name;
  final PublishMetadata metadata;
  final DateTime updatedAt;

  PublishJson toJson() => {
    'schemaVersion': 1,
    'id': id,
    'name': name,
    'metadata': metadata.toJson(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  factory MetadataTemplate.fromJson(PublishJson json) {
    _checkSchema(json);
    return MetadataTemplate(
      id: json['id'] as String,
      name: json['name'] as String,
      updatedAt: DateTime.parse(json['updatedAt'] as String),
      metadata: PublishMetadata.fromJson(json['metadata'] as PublishJson),
    );
  }
}

void _checkSchema(PublishJson json) {
  if (json['schemaVersion'] != 1) {
    throw const FormatException('Unsupported Publish Studio schema');
  }
}

List<String> publishMetadataIssues(
  PublishDestination destination,
  PublishMetadata metadata, {
  required bool isRu,
}) {
  String value(PublishField field) => metadata.value(field, destination);
  final title = value(PublishField.title);
  final tags = normalizePublishHashtags(value(PublishField.hashtags));
  final description = publishCaption(value(PublishField.description), tags);
  if (destination == PublishDestination.instagramReels) {
    final cover = value(PublishField.instagramCoverOffset);
    return [
      if (description.runes.length > 2200 ||
          RegExp(
                r'#[\p{L}\p{M}\p{N}_]+',
                unicode: true,
              ).allMatches(description).length >
              30 ||
          RegExp(r'@[a-zA-Z0-9_.]+').allMatches(description).length > 20)
        isRu
            ? 'Instagram: до 2200 символов, 30 хэштегов и 20 упоминаний.'
            : 'Instagram: up to 2200 characters, 30 hashtags and 20 mentions.',
      if (cover.isNotEmpty && (int.tryParse(cover) ?? -1) < 0)
        isRu
            ? 'Укажите позицию обложки в миллисекундах.'
            : 'Enter a cover position in milliseconds.',
    ];
  }
  if (destination.isYouTube) {
    final keywords = value(PublishField.tags)
        .split(',')
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty)
        .map((tag) => tag.contains(' ') ? '"$tag"' : tag)
        .join(',');
    return [
      if (keywords.runes.length > 500)
        isRu
            ? 'YouTube: теги превышают лимит в 500 символов.'
            : 'YouTube: tags exceed the 500 character limit.',
      if (title.trim().isEmpty ||
          title.runes.length > 100 ||
          title.contains(RegExp(r'[<>]')))
        isRu
            ? 'YouTube: название должно содержать 1–100 символов без < и >.'
            : 'YouTube: use 1–100 title characters, excluding < and >.',
      if (utf8.encode(description).length > 5000 ||
          description.contains(RegExp(r'[<>]')))
        isRu ? 'YouTube: описание с хэштегами — до 5000 байт без < и >.' : 'YouTube: description with hashtags allows up to 5000 bytes, excluding < and >.',
      if (value(PublishField.visibility).isEmpty)
        isRu ? 'Выберите видимость YouTube.' : 'Choose YouTube visibility.',
    ];
  }
  final tiktokCaption = publishCaption(
    publishCaption(title, [value(PublishField.description)]),
    tags,
  );
  return [
    if (destination == PublishDestination.tiktok && tiktokCaption.length > 2200)
      isRu
          ? 'TikTok: подпись с хэштегами превышает 2200 единиц UTF-16.'
          : 'TikTok: caption with hashtags exceeds 2200 UTF-16 units.',
  ];
}
