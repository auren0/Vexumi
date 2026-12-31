part of 'publishing_center_dialog.dart';

extension _PublishStudioDelivery on _PublishingCenterDialogState {
  PublishMetadataDraft _deliveryMetadata(
    PublishDestination d, {
    Map<String, Object?>? saved,
    bool? kids,
    bool? synthetic,
  }) => publishMetadataDraftFor(
    d,
    _draft.metadata,
    saved: saved,
    kids: kids,
    synthetic: synthetic,
  );

  Future<void> _startDelivery(
    PublishDestination d,
    PublishOperation operation, {
    PublishAttempt? prior,
  }) async {
    final selectedDraft = _draft;
    final media = selectedDraft.media;
    final account = _account(d, _integrations);
    final accountId = account?.userId;
    if (media == null ||
        accountId == null ||
        _busy ||
        !_publisher.canExecutePublish(d, operation)) {
      return;
    }
    final metadata = _deliveryMetadata(d, saved: prior?.confirmedMetadata);
    final instagram = d == PublishDestination.instagramReels;
    final cover = prior == null
        ? int.tryParse(
            _draft.metadata.value(PublishField.instagramCoverOffset, d),
          )
        : prior.confirmedMetadata['thumbnailOffsetMs'] as int?;
    bool? instagramAi = prior == null
        ? bool.tryParse(
            _draft.metadata.value(PublishField.instagramAiDisclosure, d),
          )
        : prior.confirmedMetadata['isAiGenerated'] as bool?;
    TikTokCreatorInfo? creator;
    if (prior == null && operation == PublishOperation.tiktokDirectPost) {
      _change(() => _busy = true);
      final result = await _publisher.loadTikTokCreator(isRu: _isRu);
      if (!mounted) return;
      _change(() {
        _busy = false;
        _notice = result.error;
      });
      creator = result.creator;
      if (creator == null ||
          creator.username.isEmpty ||
          creator.nickname.isEmpty) {
        return;
      }
    }
    bool? kids;
    bool? synthetic;
    String? privacy;
    var comments = false,
        duet = false,
        stitch = false,
        branded = false,
        own = false,
        consent = false;
    final current = creator;
    final duration = media.videoDurationUs ?? media.containerDurationUs;
    final canPost =
        current == null ||
        duration != null &&
            duration > 0 &&
            duration <= current.maxDurationSeconds * 1000000;
    final modes = prior == null ? publishJobModesFor(d) : <PublishJobMode>{};
    final accept = await showDialog<_DeliveryChoice>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, change) {
          final requiresYouTube = prior == null && d.isYouTube;
          Widget toggle(
            String name,
            bool value,
            ValueChanged<bool?>? onChanged,
          ) => CheckboxListTile(
            dense: true,
            value: value,
            onChanged: onChanged,
            title: Text(name),
          );
          // Scheduling needs exactly the same declarations and consent.
          final blocked =
              (instagram && prior == null && instagramAi == null) ||
              (requiresYouTube && (kids == null || synthetic == null)) ||
              (current != null &&
                  (!canPost ||
                      privacy == null ||
                      !consent ||
                      branded && privacy == 'SELF_ONLY'));
          return AlertDialog(
            title: Text(
              prior != null
                  ? _tr(
                      'Check existing operation',
                      'Проверить существующую операцию',
                    )
                  : operation == PublishOperation.tiktokInbox
                  ? _tr('Send to TikTok inbox', 'Передать в черновики TikTok')
                  : instagram
                  ? _tr('Confirm Instagram Reel', 'Подтвердить Instagram Reel')
                  : _tr('Confirm publication', 'Подтвердить публикацию'),
            ),
            scrollable: true,
            content: SizedBox(
              width: 525,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '${_destinationLabel(d)} · ${account?.username ?? accountId}',
                  ),
                  if (current != null)
                    Text('${current.nickname} · @${current.username}'),
                  Text(
                    '${p.basename(_draft.filePath)} · ${media.fingerprint.size} B · ${((duration ?? 0) / 1000000).toStringAsFixed(2)} s',
                  ),
                  if (instagram) ...[
                    Text(
                      _tr(
                        'Publish as an Instagram Reel',
                        'Опубликовать как Instagram Reel',
                      ),
                    ),
                    SelectableText(
                      publishCaption(metadata.description, metadata.hashtags),
                    ),
                    Text(
                      _tr(
                        'Cover position: ${cover ?? 0} ms',
                        'Позиция обложки: ${cover ?? 0} мс',
                      ),
                    ),
                    if (prior == null)
                      _decision(
                        _tr('AI-generated content?', 'Контент создан ИИ?'),
                        instagramAi,
                        (value) => change(() => instagramAi = value),
                      )
                    else
                      Text(
                        _tr(
                          'AI disclosure: ${instagramAi == true ? 'Yes' : 'No'}',
                          'AI-декларация: ${instagramAi == true ? 'Да' : 'Нет'}',
                        ),
                      ),
                    Text(
                      _tr(
                        'Meta verifies the final video format and account eligibility.',
                        'Meta проверяет формат ролика и право аккаунта на публикацию.',
                      ),
                    ),
                  ] else if (operation != PublishOperation.tiktokInbox) ...[
                    const SizedBox(height: 8),
                    Text(
                      metadata.title,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (d.isYouTube) Text(metadata.description),
                    Text(metadata.hashtags.join(' ')),
                    if (d.isYouTube)
                      Text(switch (metadata.youtubePrivacy) {
                        YouTubePrivacyStatus.privateVideo => _tr(
                          'Private',
                          'Приватное',
                        ),
                        YouTubePrivacyStatus.unlisted => _tr(
                          'Unlisted',
                          'По ссылке',
                        ),
                        YouTubePrivacyStatus.publicVideo => _tr(
                          'Public',
                          'Общедоступное',
                        ),
                      }),
                  ] else
                    Text(
                      _tr(
                        'Finish editing from the notification in TikTok.',
                        'Завершите редактирование из уведомления TikTok.',
                      ),
                    ),
                  if (requiresYouTube) ...[
                    _decision(
                      _tr('Made for kids?', 'Видео для детей?'),
                      kids,
                      (v) => change(() => kids = v),
                    ),
                    _decision(
                      _tr(
                        'Realistic altered or synthetic content?',
                        'Реалистичный изменённый или синтетический контент?',
                      ),
                      synthetic,
                      (v) => change(() => synthetic = v),
                    ),
                  ],
                  if (current != null) ...[
                    if (!canPost)
                      Text(
                        _tr(
                          'Duration exceeds the creator limit or is unknown.',
                          'Длительность неизвестна или превышает лимит аккаунта.',
                        ),
                      ),
                    VexumiDropdown<String>(
                      isExpanded: true,
                      value: privacy,
                      hint: Text(
                        _tr('Choose visibility', 'Выберите видимость'),
                      ),
                      items: [
                        for (final option in current.privacyOptions.toSet())
                          DropdownMenuItem(
                            value: option,
                            child: Text(_tiktokPrivacy(option)),
                          ),
                      ],
                      onChanged: canPost
                          ? (v) => change(() {
                              privacy = v;
                              consent = false;
                            })
                          : null,
                    ),
                    toggle(
                      _tr('Allow comments', 'Разрешить комментарии'),
                      comments,
                      current.commentDisabled
                          ? null
                          : (v) => change(() => comments = v == true),
                    ),
                    toggle(
                      'Duet',
                      duet,
                      current.duetDisabled
                          ? null
                          : (v) => change(() => duet = v == true),
                    ),
                    toggle(
                      'Stitch',
                      stitch,
                      current.stitchDisabled
                          ? null
                          : (v) => change(() => stitch = v == true),
                    ),
                    toggle(
                      _tr('Promotes my brand', 'Продвигает мой бренд'),
                      own,
                      (v) => change(() {
                        own = v == true;
                        consent = false;
                      }),
                    ),
                    toggle(
                      _tr(
                        'Promotes a third-party brand',
                        'Реклама стороннего бренда',
                      ),
                      branded,
                      (v) => change(() {
                        branded = v == true;
                        consent = false;
                      }),
                    ),
                    if (branded && privacy == 'SELF_ONLY')
                      Text(
                        _tr(
                          'Branded content requires a different visibility.',
                          'Выберите другую видимость для рекламы стороннего бренда.',
                        ),
                      ),
                    toggle(
                      branded
                          ? _tr(
                              'I agree to TikTok’s Music Usage Confirmation and Branded Content Policy.',
                              'Принимаю TikTok Music Usage Confirmation и Branded Content Policy.',
                            )
                          : _tr(
                              'I agree to TikTok’s Music Usage Confirmation.',
                              'Принимаю TikTok Music Usage Confirmation.',
                            ),
                      consent,
                      (v) => change(() => consent = v == true),
                    ),
                    const SelectableText(
                      'https://www.tiktok.com/legal/page/global/music-usage-confirmation/en',
                    ),
                    if (branded)
                      const SelectableText(
                        'https://www.tiktok.com/legal/page/global/bc-policy/en',
                      ),
                  ],
                  Text(
                    _tr(
                      'The platform applies its account and content restrictions.',
                      'Платформа применяет ограничения аккаунта и контента.',
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(_tr('Cancel', 'Отмена')),
              ),
              if (modes.isNotEmpty)
                OutlinedButton(
                  onPressed: blocked
                      ? null
                      : () => Navigator.pop(context, _DeliveryChoice.schedule),
                  child: Text(_tr('Schedule…', 'Запланировать…')),
                ),
              FilledButton(
                onPressed: blocked
                    ? null
                    : () => Navigator.pop(context, _DeliveryChoice.send),
                child: Text(
                  prior != null
                      ? _tr(
                          'Check status / resume',
                          'Проверить статус / продолжить',
                        )
                      : _tr('Send file', 'Отправить файл'),
                ),
              ),
            ],
          );
        },
      ),
    );
    if (accept == null ||
        !mounted ||
        _draft.id != selectedDraft.id ||
        _draft.media != media ||
        _draft.metadata != selectedDraft.metadata ||
        _busy ||
        _account(d, _integrations)?.userId != accountId) {
      return;
    }
    final options = creator == null
        ? null
        : TikTokPostOptions(
            creator: creator,
            privacy: privacy!,
            consent: consent,
            comments: comments,
            duet: duet,
            stitch: stitch,
            ownBrand: own,
            brandedContent: branded,
          );
    final draft = _draft.copyWith(
      accountIds: {..._draft.accountIds, d: accountId},
      updatedAt: DateTime.now(),
    );
    final confirmed = _deliveryMetadata(
      d,
      saved: prior?.confirmedMetadata,
      kids: kids,
      synthetic: synthetic,
    );
    final instagramOptions = instagram
        ? InstagramReelsOptions(
            thumbnailOffsetMs: cover,
            isAiGenerated: instagramAi,
          )
        : null;
    if (accept == _DeliveryChoice.schedule) {
      await _scheduleDelivery(
        d,
        operation,
        draft: draft,
        metadata: confirmed,
        tiktok: options,
        instagram: instagramOptions,
      );
      return;
    }
    _change(() {
      _draft = draft;
      _busy = true;
      _activeDestination = d;
      _notice = null;
    });
    try {
      final result = await _publisher.executePublishOperation(
        draft: draft,
        destination: d,
        operation: operation,
        attemptId: _newId(),
        metadata: confirmed,
        tiktok: options,
        instagram: instagramOptions,
        confirmed: true,
        prior: prior,
        isRu: _isRu,
        onUpdate: (_) {
          if (mounted) _change(() {});
        },
      );
      if (mounted && result == null) {
        _change(
          () => _notice = _tr(
            'Resolve the existing operation first.',
            'Сначала проверьте существующую операцию.',
          ),
        );
      }
    } finally {
      if (mounted) {
        if (instagram) ref.invalidate(instagramAccountViewProvider);
        _change(() {
          _busy = false;
          _activeDestination = null;
        });
        await _validateIdentity();
      }
    }
  }

  /// Adds the confirmed delivery to the persistent queue instead of sending
  /// it now. The scheduler later runs the same `executePublishOperation`.
  Future<void> _scheduleDelivery(
    PublishDestination d,
    PublishOperation operation, {
    required PublishDraft draft,
    required PublishMetadataDraft metadata,
    TikTokPostOptions? tiktok,
    InstagramReelsOptions? instagram,
  }) async {
    final choice = await showPublishScheduleDialog(
      context,
      modes: publishJobModesFor(d),
      fileSize: draft.media?.fingerprint.size,
    );
    if (choice == null ||
        !mounted ||
        _busy ||
        _draft.id != draft.id ||
        _draft.media != draft.media ||
        _draft.metadata != draft.metadata) {
      return;
    }
    _change(() {
      _busy = true;
      _notice = null;
    });
    try {
      final result = await ref
          .read(publishQueueProvider.notifier)
          .enqueue(
            draft: draft,
            destination: d,
            operation: operation,
            mode: choice.mode,
            schedule: choice.schedule,
            metadata: metadata,
            isRu: _isRu,
            tiktok: tiktok,
            instagram: instagram,
            missedPolicy: choice.missedPolicy,
            keepLocalCopy: choice.keepLocalCopy,
          );
      if (!mounted) return;
      final job = result.job;
      _change(() {
        if (job != null) _draft = draft;
        _notice = job == null
            ? result.issues.join('\n')
            : '${_tr('Scheduled', 'Запланировано')}: ${publishScheduleText(job.schedule, _isRu)}. '
                  '${publishModeHelp(job.mode, _isRu)}';
      });
    } finally {
      if (mounted) _change(() => _busy = false);
    }
  }

  Widget _decision(String label, bool? value, ValueChanged<bool?> change) =>
      InputDecorator(
        decoration: InputDecoration(labelText: label),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<bool>(
            value: value,
            isExpanded: true,
            isDense: true,
            borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
            focusColor: Colors.transparent,
            hint: Text(_tr('Choose an answer', 'Выберите ответ')),
            onChanged: change,
            items: [
              DropdownMenuItem(value: true, child: Text(_tr('Yes', 'Да'))),
              DropdownMenuItem(value: false, child: Text(_tr('No', 'Нет'))),
            ],
          ),
        ),
      );

  String _tiktokPrivacy(String value) => switch (value) {
    'SELF_ONLY' => _tr('Only me', 'Только я'),
    'PUBLIC_TO_EVERYONE' => _tr('Everyone', 'Все'),
    'MUTUAL_FOLLOW_FRIENDS' => _tr('Friends', 'Друзья'),
    'FOLLOWER_OF_CREATOR' => _tr('Followers', 'Подписчики'),
    _ => value,
  };

  String _operationLabel(
    PublishOperationState? state, {
    bool interrupted = false,
  }) => switch (state) {
    PublishOperationState.draft => _tr('Draft', 'Черновик'),
    PublishOperationState.validationRequired => _tr(
      'Validation required',
      'Требуется проверка',
    ),
    PublishOperationState.ready => _tr('Ready', 'Готово к отправке'),
    PublishOperationState.configurationRequired => _tr(
      'Configuration required',
      'Требуется внешняя конфигурация',
    ),
    PublishOperationState.readyToPublish => _tr(
      'Ready to publish',
      'Готово к публикации',
    ),
    PublishOperationState.publishing => _tr('Publishing', 'Публикация'),
    PublishOperationState.creatingContainer => _tr(
      'Creating container',
      'Создание контейнера',
    ),
    PublishOperationState.authorizationRequired => _tr(
      'Authorization required',
      'Требуется авторизация',
    ),
    PublishOperationState.uploading =>
      interrupted
          ? _tr('Transfer interrupted', 'Передача прервана')
          : _tr('Transferring file', 'Передача файла'),
    PublishOperationState.processing => _tr(
      'Platform processing',
      'Обработка на платформе',
    ),
    PublishOperationState.deliveredToPlatformDraft => _tr(
      'Delivered. Finish in TikTok.',
      'Доставлено в черновики. Завершите в TikTok.',
    ),
    PublishOperationState.published => _tr(
      'Confirmed by platform',
      'Подтверждено платформой',
    ),
    PublishOperationState.failed => _tr('Failed', 'Ошибка'),
    PublishOperationState.cancelled => _tr('Cancelled', 'Отменено'),
    PublishOperationState.cancellationRequested => _tr(
      'Cancellation requested',
      'Запрошена отмена',
    ),
    PublishOperationState.reconciliationRequired => _tr(
      'Remote status requires verification',
      'Требуется сверка с платформой',
    ),
    null => _tr('Previous attempt', 'Предыдущая попытка'),
  };

  List<Widget> _deliveryActions(PublishDestination d, bool busy, bool maySend) {
    final attempts = _cache
        .getPublishAttempts(_draft.id)
        .where((entry) => entry.destination == d)
        .toList();
    final latest = attempts.firstOrNull;
    final size = _draft.media?.fingerprint.size;
    final same =
        latest != null &&
        latest.fingerprint?.sha256Hex == _draft.media?.fingerprint.sha256Hex;
    final operation = latest?.operation;
    final instagram = d == PublishDestination.instagramReels;
    final active = _activeDestination == d;
    final canStart =
        !busy &&
        maySend &&
        _metadataReviewed &&
        (!same || !latest.blocksNewDelivery);
    final mayResume = switch (latest?.state) {
      PublishOperationState.uploading ||
      PublishOperationState.creatingContainer ||
      PublishOperationState.readyToPublish ||
      PublishOperationState.publishing ||
      PublishOperationState.processing ||
      PublishOperationState.reconciliationRequired ||
      PublishOperationState.cancellationRequested ||
      PublishOperationState.authorizationRequired ||
      PublishOperationState.validationRequired => latest!.blocksNewDelivery,
      _ => false,
    };
    final confirmed =
        latest?.state == PublishOperationState.published &&
        d.isYouTube &&
        latest?.remoteId != null;
    Widget action(PublishOperation operation, String label) => OutlinedButton(
      onPressed: canStart && _publisher.canExecutePublish(d, operation)
          ? () => _startDelivery(d, operation)
          : null,
      child: Text(label),
    );
    return [
      if (!instagram &&
          latest == null &&
          _account(d, _integrations)?.connected == true &&
          !(d.isYouTube
              ? _publisher.canExecutePublish(d, PublishOperation.youtubeVideo)
              : _publisher.canExecutePublish(
                      d,
                      PublishOperation.tiktokDirectPost,
                    ) ||
                    _publisher.canExecutePublish(
                      d,
                      PublishOperation.tiktokInbox,
                    )))
        Text(
          _tr(
            'Reconnect to grant publishing permissions.',
            'Подключите аккаунт заново с разрешениями на публикацию.',
          ),
        ),
      if (latest != null) ...[
        Text(
          instagram && active && latest.state == PublishOperationState.ready
              ? _tr('Preparing verified MP4', 'Подготовка проверенного MP4')
              : _operationLabel(latest.state, interrupted: !active && !busy),
        ),
        if (size != null && same)
          Text(
            '${latest.confirmedBytes} / $size ${_tr('bytes acknowledged', 'байт подтверждено')}',
          ),
        if (size != null &&
            active &&
            latest.state == PublishOperationState.uploading)
          LinearProgressIndicator(
            value: instagram
                ? null
                : (latest.confirmedBytes / size).clamp(0, 1),
          ),
        if (active &&
            (latest.state == PublishOperationState.processing ||
                latest.state == PublishOperationState.creatingContainer ||
                latest.state == PublishOperationState.publishing))
          const LinearProgressIndicator(),
        if (latest.history.lastOrNull?.error case final String error)
          Text(error),
        if (confirmed) SelectableText('https://youtu.be/${latest.remoteId}'),
        if (instagram &&
            latest.state == PublishOperationState.published &&
            latest.permalink != null)
          SelectableText(latest.permalink!),
        if ((confirmed ? latest.confirmedMetadata['cover'] : null)
            case final String cover when cover.isNotEmpty)
          TextButton(
            onPressed: busy
                ? null
                : () async {
                    _change(() => _busy = true);
                    try {
                      final ok = await _publisher.publishYouTubeThumbnail(
                        latest,
                        cover,
                        isRu: _isRu,
                      );
                      if (mounted) {
                        _change(
                          () => _notice = ok
                              ? _tr('Thumbnail uploaded.', 'Обложка загружена.')
                              : _tr(
                                  'Thumbnail upload failed. Video remains on YouTube.',
                                  'Не удалось загрузить обложку. Видео уже на YouTube.',
                                ),
                        );
                      }
                    } finally {
                      if (mounted) _change(() => _busy = false);
                    }
                  },
            child: Text(
              _tr('Upload thumbnail separately', 'Загрузить обложку отдельно'),
            ),
          ),
        ExpansionTile(
          title: Text(_tr('Operation history', 'История операций')),
          children: [
            for (final attempt in attempts)
              for (final transition in attempt.history.reversed)
                ListTile(
                  dense: true,
                  title: Text(_operationLabel(transition.state)),
                  subtitle: Text(
                    [
                      transition.at.toLocal().toString(),
                      transition.error,
                    ].nonNulls.join(' · '),
                  ),
                ),
          ],
        ),
      ],
      Wrap(
        spacing: 6,
        children: [
          if (d.isYouTube)
            action(
              PublishOperation.youtubeVideo,
              _tr('Send to YouTube', 'Отправить на YouTube'),
            ),
          if (d == PublishDestination.tiktok) ...[
            action(
              PublishOperation.tiktokDirectPost,
              _tr('Direct Post', 'Прямая публикация'),
            ),
            action(
              PublishOperation.tiktokInbox,
              _tr('Send to TikTok inbox', 'Передать в черновики TikTok'),
            ),
          ],
          if (instagram)
            action(
              PublishOperation.instagramReels,
              latest != null && same && !latest.blocksNewDelivery
                  ? _tr('Retry Instagram', 'Повторить Instagram')
                  : _tr('Send to Instagram', 'Отправить в Instagram'),
            ),
          if (mayResume && same && operation != null)
            OutlinedButton(
              onPressed: !busy && _publisher.canExecutePublish(d, operation)
                  ? () => _startDelivery(d, operation, prior: latest)
                  : null,
              child: Text(
                _tr('Check status / resume', 'Проверить статус / продолжить'),
              ),
            ),
        ],
      ),
    ];
  }
}
