part of 'platform_integrations_service.dart';

final instagramAccountViewProvider = FutureProvider.autoDispose((ref) async {
  final publisher = ref.watch(platformIntegrationsProvider.notifier);
  final oauth = ref.watch(instagramOAuthProvider);
  final status = await publisher.instagramAccountStatus();
  return (
    status: status,
    type: oauth.account?.type,
    expired: oauth.account?.expired == true,
    issue: oauth.issue?.name,
  );
});

extension PublishOperations on PlatformIntegrationsNotifier {
  Future<InstagramAuthorization> instagramAvailability() async {
    await _getVault();
    return _instagramOAuth.availability;
  }

  Future<InstagramAuthorization> beginInstagramAuthorization() async {
    await _getVault();
    return _instagramOAuth.begin();
  }

  Future<InstagramAuthorization> completeInstagramAuthorization() async {
    await _getVault();
    return _instagramOAuth.complete();
  }

  Future<bool> disconnectInstagram() async {
    await _getVault();
    if (_activePublishPlatform == ContentPlatform.instagram) {
      stopPublicationTransfer();
    }
    return _instagramOAuth.disconnect();
  }

  PlatformAccountStatus _publishAccount(ContentPlatform platform) =>
      switch (platform) {
        ContentPlatform.youtube => publicationState.youtube,
        ContentPlatform.tiktok => publicationState.tiktok,
        ContentPlatform.twitch => publicationState.twitch,
        ContentPlatform.instagram => _instagramStatus(),
      };

  PlatformAccountStatus _instagramStatus() {
    final account = _instagramOAuth.account;
    return PlatformAccountStatus(
      platform: ContentPlatform.instagram,
      connected: account != null,
      userId: account?.id,
      username: account?.username,
      scopes: account?.scopes ?? const [],
      expiresAtIso: account?.expiresAt.toUtc().toIso8601String(),
      clientIdConfigured: _instagramOAuth.configured,
    );
  }

  Future<PlatformAccountStatus> instagramAccountStatus() async {
    await _getVault();
    return _instagramStatus();
  }

  Future<String?> _publishToken(
    ContentPlatform platform,
    SecureCredentialsService vault,
    String expectedAccount, {
    required bool isRu,
    bool refresh = false,
  }) async {
    final account = _publishAccount(platform);
    if (!account.connected || account.userId != expectedAccount) return null;
    if (refresh ||
        account.isTokenExpired ||
        platform == ContentPlatform.instagram &&
            _instagramOAuth.account?.expired == true) {
      if (!await refreshPlatformToken(platform, isRu: isRu) ||
          _publishAccount(platform).userId != expectedAccount) {
        return null;
      }
    }
    if (platform == ContentPlatform.instagram) {
      final current = _instagramOAuth.account;
      return current?.id == expectedAccount && current?.expired == false
          ? current?.accessToken
          : null;
    }
    return vault.getSecret(
      platform == ContentPlatform.youtube
          ? PlatformIntegrationsNotifier._kYoutubeAccessToken
          : PlatformIntegrationsNotifier._kTiktokAccessToken,
    );
  }

  Future<({TikTokCreatorInfo? creator, String? error})> loadTikTokCreator({
    required bool isRu,
  }) async {
    final account = publicationState.tiktok;
    final id = account.userId;
    if (id == null ||
        !const TikTokPublishAdapter().authorized(
          account,
          PublishOperation.tiktokDirectPost,
        )) {
      return (
        creator: null,
        error: isRu
            ? 'Требуется разрешение TikTok video.publish.'
            : 'TikTok video.publish permission is required.',
      );
    }
    final token = await _publishToken(
      ContentPlatform.tiktok,
      await _getVault(),
      id,
      isRu: isRu,
    );
    if (token == null) {
      return (creator: null, error: 'TikTok authorization is required.');
    }
    return (await _getApiClients()).queryTikTokCreator(token);
  }

  bool canExecutePublish(
    PublishDestination destination,
    PublishOperation operation,
  ) {
    final adapter = publishAdapterFor(destination);
    return adapter != null &&
        adapter.operations.contains(operation) &&
        adapter.authorized(_publishAccount(adapter.platform), operation);
  }

  Future<PublishAttempt?> executePublishOperation({
    required PublishDraft draft,
    required PublishDestination destination,
    required PublishOperation operation,
    required String attemptId,
    required PublishMetadataDraft metadata,
    required bool isRu,
    required void Function(PublishAttempt) onUpdate,
    TikTokPostOptions? tiktok,
    InstagramReelsOptions? instagram,
    bool confirmed = false,
    PublishAttempt? prior,
    void Function(PlatformUploadResult)? onResult,
  }) async {
    final isInstagram = destination == PublishDestination.instagramReels;
    if (isInstagram) await _getVault();
    if (publicationState.isPublishing || isInstagram && !confirmed) return null;
    final adapter = publishAdapterFor(destination);
    final media = draft.media;
    if (adapter == null ||
        media == null ||
        !adapter.operations.contains(operation)) {
      return null;
    }
    final account = _publishAccount(adapter.platform);
    final id = account.userId;
    if (isInstagram && !account.clientIdConfigured) {
      return PublishAttempt(
        id: attemptId,
        draftId: draft.id,
        destination: destination,
        startedAt: DateTime.now().toUtc(),
        operation: operation,
        outcome: PublishAttemptOutcome.failed,
      ).advance(
        PublishOperationState.configurationRequired,
        error: 'An Instagram OAuth broker is required.',
      );
    }
    if (id == null && isInstagram) {
      return PublishAttempt(
        id: attemptId,
        draftId: draft.id,
        destination: destination,
        startedAt: DateTime.now().toUtc(),
        operation: operation,
        outcome: PublishAttemptOutcome.failed,
      ).advance(
        PublishOperationState.authorizationRequired,
        error: 'An authorized professional Instagram account is required.',
      );
    }
    if (id == null || (draft.accountIds[destination] ?? id) != id) return null;
    final cache = publicationCache;
    final saved = cache.getPublishAttempts(draft.id);
    if (isInstagram &&
        prior == null &&
        cache.hasInstagramDeliveryConflict(
          attemptId,
          id,
          media.fingerprint.sha256Hex,
        )) {
      return null;
    }
    if (prior == null &&
        saved.any((entry) {
          final sameDestination =
              entry.destination == destination ||
              entry.destination.isYouTube && destination.isYouTube;
          return sameDestination &&
              entry.fingerprint?.sha256Hex == media.fingerprint.sha256Hex &&
              entry.accountId == id &&
              entry.blocksNewDelivery;
        })) {
      return null;
    }
    final requestedPrior = prior;
    if (requestedPrior != null &&
        (requestedPrior.draftId != draft.id ||
            requestedPrior.destination != destination ||
            requestedPrior.operation != operation ||
            requestedPrior.accountId != id ||
            requestedPrior.fingerprint?.matches(media.fingerprint) != true ||
            !saved.any(
              (entry) =>
                  entry.id == requestedPrior.id &&
                  entry.updatedAt == requestedPrior.updatedAt,
            ))) {
      return null;
    }
    if (isInstagram && prior != null) {
      prior = saved.firstWhere((entry) => entry.id == prior!.id);
      if (prior.destination != destination ||
          prior.operation != operation ||
          prior.accountId != id ||
          prior.fingerprint?.matches(media.fingerprint) != true) {
        return null;
      }
    }
    // A stored attempt is continued only through [prior]. Reusing its id for a
    // new delivery would overwrite its history and remote identifiers.
    if (prior == null && cache.getPublishAttempt(attemptId) != null) {
      return null;
    }
    final now = DateTime.now().toUtc();
    var attempt =
        prior ??
        PublishAttempt(
          id: attemptId,
          draftId: draft.id,
          destination: destination,
          accountId: id,
          startedAt: now,
          outcome: PublishAttemptOutcome.uploading,
          fingerprint: media.fingerprint,
          operation: operation,
          confirmedMetadata: publishConfirmedMetadata(
            destination: destination,
            draftMetadata: draft.metadata,
            metadata: metadata,
            tiktok: tiktok,
            instagram: instagram,
          ),
        ).advance(PublishOperationState.draft);
    if (attempt.state == PublishOperationState.published ||
        attempt.state == PublishOperationState.deliveredToPlatformDraft) {
      return attempt;
    }
    final snapshot = attempt.confirmedMetadata;
    final outgoingMetadata = isInstagram
        ? PublishMetadataDraft(
            title: '',
            description: snapshot['description'] as String,
            hashtags: List<String>.unmodifiable(snapshot['hashtags'] as List),
            destination: destination,
          )
        : metadata;
    final publishRequested =
        prior?.history.any(
          (transition) => transition.state == PublishOperationState.publishing,
        ) ??
        false;
    final instagramOptions = isInstagram
        ? InstagramReelsOptions(
            thumbnailOffsetMs: snapshot['thumbnailOffsetMs'] as int?,
            isAiGenerated: snapshot['isAiGenerated'] as bool?,
          )
        : null;
    final key = 'publishing.session.${attempt.id}';
    final cancellation = AiCancellationToken();
    setPublicationActivity(cancellation, platform: adapter.platform);

    void update(
      PublishOperationState state, {
      int? bytes,
      String? remoteId,
      String? containerId,
      String? permalink,
      String? error,
      int? status,
      bool sessionCreated = false,
    }) {
      attempt = attempt.advance(
        state,
        bytes: bytes,
        id: remoteId,
        containerId: containerId,
        permalink: permalink,
        error: error,
        httpStatus: status,
        sessionCreated: sessionCreated,
      );
      cache.savePublishAttempt(attempt);
      onUpdate(attempt);
    }

    Directory? transferDirectory;
    File? stagedFile;
    RandomAccessFile? instagramLock;
    var requestsStarted = false;
    try {
      if (isInstagram) {
        // A second running editor must not inspect and publish the same
        // container alongside this one. The OS releases the lock on exit.
        try {
          instagramLock = File(
            p.join(cache.cacheRootPath!, 'instagram-publish.lock'),
          ).openSync(mode: FileMode.append);
          instagramLock.lockSync(FileLock.exclusive);
        } on FileSystemException {
          return null;
        }
        final existing = prior;
        if (existing == null
            ? cache.hasInstagramDeliveryConflict(
                attemptId,
                id,
                media.fingerprint.sha256Hex,
              )
            : !cache
                  .getPublishAttempts(draft.id)
                  .any(
                    (entry) =>
                        entry.id == existing.id &&
                        entry.updatedAt == existing.updatedAt,
                  )) {
          return null;
        }
      }
      cache.savePublishDraft(draft);
      if (isInstagram && prior == null) {
        final issues = publishMetadataIssues(
          destination,
          draft.metadata,
          isRu: isRu,
        );
        if (issues.isNotEmpty) {
          update(PublishOperationState.validationRequired, error: issues.first);
          return attempt;
        }
      }
      if (adapter.checkMedia(destination, media) ==
          PublishFileCompatibility.incompatible) {
        update(
          PublishOperationState.validationRequired,
          error: isRu ? 'Проверьте MP4 повторно.' : 'Verify the MP4 again.',
        );
        return attempt;
      }
      if (instagramOptions?.thumbnailOffsetMs case final offset?) {
        final duration = media.videoDurationUs ?? media.containerDurationUs;
        if (offset < 0 || duration == null || offset * 1000 >= duration) {
          update(
            PublishOperationState.validationRequired,
            error:
                'The Instagram cover frame must be inside the verified video.',
          );
          return attempt;
        }
      }
      if (!adapter.authorized(account, operation)) {
        update(
          PublishOperationState.authorizationRequired,
          error: 'Required OAuth permissions are missing.',
        );
        return attempt;
      }
      final vault = await _getVault();
      final storedSession = vault.getSecret(key);
      if (prior != null &&
          prior.remoteId == null &&
          prior.containerId == null &&
          storedSession == null) {
        update(
          PublishOperationState.reconciliationRequired,
          error: 'No recoverable remote identifier is available.',
        );
        return attempt;
      }
      final token = await _publishToken(
        adapter.platform,
        vault,
        id,
        isRu: isRu,
      );
      if (token == null) {
        update(
          PublishOperationState.authorizationRequired,
          error: 'Reconnect the confirmed account.',
        );
        return attempt;
      }
      if (cancellation.isCancelled) {
        update(
          prior == null
              ? PublishOperationState.cancelled
              : PublishOperationState.reconciliationRequired,
        );
        return attempt;
      }
      if (prior == null) update(PublishOperationState.ready);
      final source = File(draft.filePath);
      if (!destination.isYouTube || prior?.remoteId == null) {
        final before = await source.stat();
        if (before.type != FileSystemEntityType.file ||
            before.size != media.fingerprint.size ||
            before.modified.microsecondsSinceEpoch !=
                media.fingerprint.modifiedUs) {
          update(
            PublishOperationState.validationRequired,
            error: 'The confirmed MP4 changed or is missing.',
          );
          return attempt;
        }
        // Own the bytes used by every retry and range request during this run.
        // The source can be moved or replaced by another app after this copy.
        transferDirectory = await Directory(publicationCache.cacheRootPath!)
            .createTemp('publish-transfer-');
        stagedFile = File(p.join(transferDirectory.path, 'source.mp4'));
        final output = stagedFile.openWrite();
        try {
          await output.addStream(
            source.openRead().takeWhile((_) => !cancellation.isCancelled),
          );
        } finally {
          await output.close();
        }
        if (cancellation.isCancelled) {
          update(
            prior == null
                ? PublishOperationState.cancelled
                : PublishOperationState.cancellationRequested,
          );
          return attempt;
        }
        final staged = await PublishFileFingerprint.read(stagedFile.path);
        final after = await source.stat();
        if (staged.sha256Hex != media.fingerprint.sha256Hex ||
            staged.size != media.fingerprint.size ||
            after.type != before.type ||
            after.modified != before.modified ||
            after.size != before.size) {
          update(
            PublishOperationState.validationRequired,
            error: 'The confirmed MP4 changed during preparation.',
          );
          return attempt;
        }
      }
      final current = _publishAccount(adapter.platform);
      if (current.userId != id || !adapter.authorized(current, operation)) {
        update(
          PublishOperationState.authorizationRequired,
          error: 'The confirmed account or its scopes changed.',
        );
        return attempt;
      }
      if (cancellation.isCancelled) {
        update(
          prior == null
              ? PublishOperationState.cancelled
              : PublishOperationState.cancellationRequested,
        );
        return attempt;
      }
      update(
        isInstagram
            ? prior == null
                  ? PublishOperationState.creatingContainer
                  : PublishOperationState.processing
            : PublishOperationState.uploading,
      );
      cancellation.onCancel(() {
        if (attempt.state != PublishOperationState.published) {
          update(PublishOperationState.cancellationRequested);
        }
      });
      requestsStarted = true;
      final result = await adapter.execute(
        PublishAdapterRequest(
          client: await _getApiClients(),
          accessToken: token,
          file: stagedFile ?? source,
          media: media,
          draft: outgoingMetadata,
          operation: operation,
          cancel: cancellation,
          record: (event) {
            if (event.sessionUrl case final url?) vault.setSecret(key, url);
            update(
              event.state,
              bytes: event.bytes,
              remoteId: event.remoteId,
              containerId: event.containerId,
              permalink: event.permalink,
              sessionCreated: event.sessionUrl != null,
            );
          },
          isRu: isRu,
          tiktok: tiktok,
          instagram: instagramOptions,
          accountId: id,
          confirmed: confirmed,
          containerId: prior?.containerId,
          publishRequested: publishRequested,
          sessionUrl: storedSession,
          remoteId: prior?.remoteId,
          refresh: () => _publishToken(
            adapter.platform,
            vault,
            id,
            isRu: isRu,
            refresh: true,
          ),
        ),
      );
      onResult?.call(result);
      final next =
          result.operationState ??
          switch (result.httpStatusCode) {
            401 || 403 => PublishOperationState.authorizationRequired,
            _ => PublishOperationState.failed,
          };
      update(
        next,
        remoteId: destination.isYouTube || isInstagram
            ? result.remoteVideoId
            : result.tiktokPublishId,
        error: result.errorMessage,
        status: result.httpStatusCode,
      );
      if (next == PublishOperationState.published ||
          next == PublishOperationState.deliveredToPlatformDraft ||
          next == PublishOperationState.cancelled) {
        vault.deleteSecret(key);
      }
      if (isInstagram &&
          next == PublishOperationState.authorizationRequired &&
          _instagramOAuth.account?.accessToken == token) {
        _instagramOAuth.invalidate();
      }
      return attempt;
    } on Exception catch (failure) {
      final errorCode = failure is FileSystemException
          ? failure.osError?.errorCode
          : null;
      final diskFull = Platform.isWindows
          ? errorCode == 112 || errorCode == 39
          : errorCode == 28;
      update(
        requestsStarted || prior?.blocksNewDelivery == true
            ? PublishOperationState.reconciliationRequired
            : PublishOperationState.failed,
        error: requestsStarted
            ? 'Operation interrupted.'
            : diskFull
            ? isRu
                  ? 'Недостаточно места на диске для подготовки MP4 к отправке.'
                  : 'Not enough free disk space to prepare the MP4 for transfer.'
            : 'Could not prepare the confirmed MP4.',
      );
      return attempt;
    } finally {
      try {
        if (stagedFile != null && await stagedFile.exists()) {
          await stagedFile.delete();
        }
        if (transferDirectory != null) await transferDirectory.delete();
      } on FileSystemException {
        // The quarantined copy is never used for a later attempt.
      } finally {
        try {
          await instagramLock?.close();
        } finally {
          setPublicationActivity(null);
        }
      }
    }
  }

  /// Whether the queued job's account is still connected with the needed
  /// permissions. Read-only; used ahead of the scheduled time.
  Future<PublishJobAttention?> publishJobAuthorization(PublishJob job) async {
    final adapter = publishAdapterFor(job.destination);
    if (adapter == null) return PublishJobAttention.validation;
    if (job.destination == PublishDestination.instagramReels) {
      await _getVault();
      if (!_publishAccount(adapter.platform).clientIdConfigured) {
        return PublishJobAttention.configuration;
      }
    }
    final account = _publishAccount(adapter.platform);
    if (account.userId != job.accountId ||
        !adapter.authorized(account, job.operation)) {
      return PublishJobAttention.authorization;
    }
    final token = await _publishToken(
      adapter.platform,
      await _getVault(),
      job.accountId,
      isRu: false,
    );
    return token == null ? PublishJobAttention.authorization : null;
  }

  /// Instagram API publishing quota of the confirmed account.
  Future<({int? used, int? total, bool authorization, String? error})>
  instagramPublishingQuota(String accountId) async {
    final token = await _publishToken(
      ContentPlatform.instagram,
      await _getVault(),
      accountId,
      isRu: false,
    );
    if (token == null) {
      return (used: null, total: null, authorization: true, error: null);
    }
    return (await _getApiClients()).instagramPublishingQuota(
      accessToken: token,
      accountId: accountId,
    );
  }

  /// Read-only YouTube status of a delivered video.
  Future<PlatformUploadResult?> youtubePublicationStatus(
    String accountId,
    String videoId,
  ) async {
    final token = await _publishToken(
      ContentPlatform.youtube,
      await _getVault(),
      accountId,
      isRu: false,
    );
    if (token == null) return null;
    return (await _getApiClients()).getYouTubePublicationStatus(
      accessToken: token,
      videoId: videoId,
      isRu: false,
    );
  }

  /// Account the queued job will publish with; reminders may have none.
  String? publishJobAccount(PublishDraft draft, PublishDestination destination) {
    final adapter = publishAdapterFor(destination);
    if (adapter == null) return null;
    return _publishAccount(adapter.platform).userId ??
        draft.accountIds[destination];
  }

  /// Problems that prevent queueing [destination] of [draft]. Uses the same
  /// adapters, permissions, metadata rules and duplicate checks as delivery.
  Future<List<String>> publishJobIssues({
    required PublishDraft draft,
    required PublishDestination destination,
    required PublishOperation operation,
    required PublishJobMode mode,
    required DateTime runAtUtc,
    required DateTime nowUtc,
    required Map<String, Object?> snapshot,
    required bool isRu,
  }) async {
    await credentialsLoaded;
    String tr(String en, String ru) => isRu ? ru : en;
    final adapter = publishAdapterFor(destination);
    if (adapter == null || !adapter.operations.contains(operation)) {
      return [tr('This platform operation is not supported.', 'Эта операция платформы не поддерживается.')];
    }
    if (!publishJobModesFor(destination).contains(mode)) {
      return [tr('This scheduling mode is not available for the platform.', 'Этот режим расписания недоступен для платформы.')];
    }
    final media = draft.media;
    if (media == null || draft.preparation != PublishPreparation.verified) {
      return [tr('Verify the MP4 first.', 'Сначала проверьте MP4.')];
    }
    final issues = <String>[];
    try {
      final stat = await File(draft.filePath).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != media.fingerprint.size ||
          stat.modified.microsecondsSinceEpoch != media.fingerprint.modifiedUs) {
        issues.add(tr('The confirmed MP4 changed or is missing.', 'Подтверждённый MP4 изменён или отсутствует.'));
      }
    } on FileSystemException {
      issues.add(tr('The confirmed MP4 changed or is missing.', 'Подтверждённый MP4 изменён или отсутствует.'));
    }
    if (!runAtUtc.isAfter(nowUtc.add(const Duration(minutes: 1)))) {
      issues.add(tr('Choose a time at least one minute ahead.', 'Выберите время минимум на минуту позже текущего.'));
    } else if (mode == PublishJobMode.platformScheduled &&
        runAtUtc.difference(nowUtc) < publishPlatformLead) {
      issues.add(tr('YouTube needs at least 15 minutes to receive the video before the publish time.', 'YouTube нужно минимум 15 минут, чтобы получить видео до времени публикации.'));
    }
    final isInstagram = destination == PublishDestination.instagramReels;
    if (isInstagram) await _getVault();
    final account = _publishAccount(adapter.platform);
    final accountId = account.userId;
    if (mode != PublishJobMode.reminder) {
      if (isInstagram && !account.clientIdConfigured) {
        issues.add(tr('An Instagram OAuth broker is required.', 'Требуется Instagram OAuth broker.'));
      } else if (accountId == null ||
          (draft.accountIds[destination] ?? accountId) != accountId) {
        issues.add(tr('Connect the confirmed account.', 'Подключите подтверждённый аккаунт.'));
      } else if (!adapter.authorized(account, operation)) {
        issues.add(tr('Required OAuth permissions are missing.', 'Нет нужных разрешений OAuth.'));
      }
      // YouTube makes a video with `publishAt` public at that time.
      if (mode == PublishJobMode.platformScheduled &&
          snapshot['privacy'] != YouTubePrivacyStatus.publicVideo.name) {
        issues.add(tr('YouTube scheduled publishing makes the video public. Set visibility to Public or choose sending from Vexumi.', 'Отложенная публикация YouTube делает видео общедоступным. Выберите видимость «Общедоступное» или отправку из Vexumi.'));
      }
      if (destination.isYouTube &&
          (snapshot['madeForKids'] == null ||
              snapshot['containsSyntheticMedia'] == null)) {
        issues.add(tr('YouTube audience and synthetic content declarations must be explicit.', 'Ответьте на вопросы YouTube об аудитории и синтетическом контенте.'));
      }
      if (operation == PublishOperation.tiktokDirectPost &&
          (snapshot['tiktokPrivacy'] == null ||
              snapshot['consent'] != true ||
              snapshot['brandedContent'] == true &&
                  snapshot['tiktokPrivacy'] == 'SELF_ONLY')) {
        issues.add(tr('TikTok privacy and consent are required.', 'Для TikTok нужны видимость и согласие.'));
      }
      if (isInstagram) {
        if (snapshot['isAiGenerated'] == null) {
          issues.add(tr('Answer the Instagram AI declaration.', 'Ответьте на вопрос Instagram об AI.'));
        }
        if (snapshot['thumbnailOffsetMs'] case final int offset) {
          final duration = media.videoDurationUs ?? media.containerDurationUs;
          if (offset < 0 || duration == null || offset * 1000 >= duration) {
            issues.add(tr('The Instagram cover frame must be inside the verified video.', 'Кадр обложки Instagram должен быть внутри проверенного видео.'));
          }
        }
      }
    }
    issues.addAll(
      publishMetadataIssues(destination, draft.metadata, isRu: isRu),
    );
    if (adapter.checkMedia(destination, media) ==
        PublishFileCompatibility.incompatible) {
      issues.add(tr('The MP4 does not meet the platform requirements.', 'MP4 не соответствует требованиям платформы.'));
    }
    final owner = accountId ?? draft.accountIds[destination];
    if (owner != null) {
      final cache = publicationCache;
      final delivered = cache.getPublishAttempts(draft.id).any(
        (entry) =>
            (entry.destination == destination ||
                entry.destination.isYouTube && destination.isYouTube) &&
            entry.fingerprint?.sha256Hex == media.fingerprint.sha256Hex &&
            entry.accountId == owner &&
            entry.blocksNewDelivery,
      );
      if (delivered ||
          isInstagram &&
              cache.hasInstagramDeliveryConflict(
                '',
                owner,
                media.fingerprint.sha256Hex,
              )) {
        issues.add(tr('This video was already delivered or is still in progress for this account.', 'Это видео уже отправлено или ещё обрабатывается для этого аккаунта.'));
      }
    }
    return issues;
  }

  Future<bool> publishYouTubeThumbnail(
    PublishAttempt attempt,
    String filePath, {
    required bool isRu,
  }) async {
    final id = attempt.remoteId;
    final account = attempt.accountId;
    if (!attempt.destination.isYouTube ||
        id == null ||
        account == null ||
        attempt.state != PublishOperationState.published ||
        publicationState.isPublishing) {
      return false;
    }
    final token = await _publishToken(
      ContentPlatform.youtube,
      await _getVault(),
      account,
      isRu: isRu,
    );
    return token != null &&
        await (await _getApiClients()).uploadYouTubeThumbnail(
          accessToken: token,
          videoId: id,
          file: File(filePath),
        );
  }
}
