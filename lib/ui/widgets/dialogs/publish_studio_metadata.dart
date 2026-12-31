part of 'publishing_center_dialog.dart';

extension _PublishStudioMetadata on _PublishingCenterDialogState {
  Widget _platforms(PlatformIntegrationsState integrations, bool busy) =>
      _section(_tr('Platforms and accounts', 'Платформы и аккаунты'), [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final d in PublishDestination.values)
              FilterChip(
                label: Text(_destinationLabel(d)),
                selected: _draft.destinations.contains(d),
                onSelected: busy
                    ? null
                    : (selected) => _change(() {
                        _metadataReviewed = false;
                        final destinations = {..._draft.destinations};
                        final accounts = {..._draft.accountIds};
                        if (selected) {
                          destinations.add(d);
                          if (_account(d, integrations)?.userId
                              case final String id) {
                            accounts[d] = id;
                          }
                        } else {
                          destinations.remove(d);
                          accounts.remove(d);
                          if (_metadataPlatform == d) _metadataPlatform = null;
                        }
                        _draft = _draft.copyWith(
                          destinations: destinations,
                          accountIds: accounts,
                        );
                      }),
              ),
          ],
        ),
        CheckboxListTile(
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          value: _metadataReviewed,
          onChanged: busy
              ? null
              : (value) => _change(() => _metadataReviewed = value ?? false),
          title: Text(
            _tr(
              'I reviewed the metadata for the selected platforms.',
              'Я проверил(а) метаданные для выбранных платформ.',
            ),
          ),
        ),
        for (final d in PublishDestination.values.where(
          _draft.destinations.contains,
        ))
          _platformStatus(d, integrations, busy),
      ]);

  Widget _platformStatus(
    PublishDestination d,
    PlatformIntegrationsState integrations,
    bool busy,
  ) {
    final capability = PublishCapabilities.forDestination(d);
    final media = capability.checkMedia(_draft.media, _draft.preparation, d);
    final account = _account(d, integrations);
    final savedId = _draft.accountIds[d];
    final accountChanged = savedId != null && savedId != account?.userId;
    final readiness = capability.accountReadiness(
      configured: account?.clientIdConfigured ?? false,
      connected: account?.connected ?? false,
    );
    final issues = publishMetadataIssues(d, _draft.metadata, isRu: _isRu);
    final instagram = d == PublishDestination.instagramReels;
    final offset = int.tryParse(
      _draft.metadata.value(PublishField.instagramCoverOffset, d),
    );
    final duration =
        _draft.media?.videoDurationUs ?? _draft.media?.containerDurationUs;
    if (instagram &&
        offset != null &&
        duration != null &&
        offset * 1000 >= duration) {
      issues.add(
        _tr(
          'Cover position is outside this MP4.',
          'Позиция обложки за пределами MP4.',
        ),
      );
    }
    final mediaLabel = switch (media) {
      PublishFileCompatibility.compatible => _tr(
        'Local MP4 check passed',
        'Локальная проверка MP4 пройдена',
      ),
      PublishFileCompatibility.incompatible => _tr(
        'Incompatible file',
        'Файл несовместим',
      ),
      PublishFileCompatibility.needsReview => _tr(
        'File needs review',
        'Файл требует проверки',
      ),
    };
    final accountLabel = switch (readiness) {
      PublishAccountReadiness.configurationRequired => _tr(
        'External configuration required',
        'Требуется внешняя конфигурация',
      ),
      PublishAccountReadiness.authorizationRequired => _tr(
        'Authorization required',
        'Требуется авторизация',
      ),
      PublishAccountReadiness.unavailable => _tr(
        'Manual publication',
        'Ручная публикация',
      ),
      PublishAccountReadiness.needsReview => _tr(
        'Account eligibility needs review',
        'Возможности аккаунта требуют проверки',
      ),
    };
    final landscape =
        _draft.media != null &&
        _draft.media!.displayWidth > _draft.media!.displayHeight;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _destinationLabel(d),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            d == PublishDestination.localFile
                ? mediaLabel
                : [
                    mediaLabel,
                    account?.username,
                    accountLabel,
                  ].nonNulls.join(' · '),
          ),
          if (d == PublishDestination.tiktok &&
              _draft.media != null &&
              media == PublishFileCompatibility.incompatible)
            Text(
              _tr(
                'TikTok requires a supported codec, 23–60 FPS, 360–4096 px sides and up to 4 GB.',
                'TikTok требует поддерживаемый кодек, 23–60 FPS, стороны 360–4096 пкс и файл до 4 ГБ.',
              ),
            ),
          if (d == PublishDestination.youtubeShorts &&
              (landscape || (_draft.media?.videoDurationUs ?? 0) > 180000000))
            Text(
              _tr(
                'Landscape videos or videos over 3 minutes may be classified as standard YouTube videos.',
                'Горизонтальный ролик или ролик длиннее 3 минут может быть классифицирован как обычное видео YouTube.',
              ),
            ),
          if ((d == PublishDestination.instagramReels ||
                  d == PublishDestination.tiktok) &&
              landscape)
            Text(
              _tr(
                'Landscape video. Review the framing for vertical playback.',
                'Горизонтальный ролик. Проверьте кадрирование для вертикального просмотра.',
              ),
            ),
          if (accountChanged) ...[
            Text(
              _tr(
                'The draft belongs to another account.',
                'Черновик привязан к другому аккаунту.',
              ),
            ),
            if (account?.userId case final String id)
              TextButton(
                onPressed: busy
                    ? null
                    : () => _change(() {
                        _draft = _draft.copyWith(
                          accountIds: {..._draft.accountIds, d: id},
                        );
                      }),
                child: Text(
                  _tr(
                    'Use connected account',
                    'Использовать подключённый аккаунт',
                  ),
                ),
              ),
          ],
          for (final issue in issues)
            Text(
              issue,
              style: TextStyle(color: VexumiColors.of(context).warning),
            ),
          if (instagram) ...[
            InstagramAccountControls(isRu: _isRu, enabled: !busy),
            Text(
              _tr(
                'Manual publication is available. Use the exported MP4 and the caption below.',
                'Доступна ручная публикация. Используйте экспортированный MP4 и подпись ниже.',
              ),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => Clipboard.setData(
                      ClipboardData(
                        text: publishCaption(
                          _draft.metadata.value(PublishField.description, d),
                          normalizePublishHashtags(
                            _draft.metadata.value(PublishField.hashtags, d),
                          ),
                        ),
                      ),
                    ),
              child: Text(
                _tr('Copy Instagram caption', 'Копировать подпись Instagram'),
              ),
            ),
          ],
          if (!d.isLocalOnly || instagram)
            ..._deliveryActions(
              d,
              busy,
              account?.connected == true &&
                  !accountChanged &&
                  _draft.media != null &&
                  media != PublishFileCompatibility.incompatible &&
                  issues.isEmpty,
            ),
        ],
      ),
    );
  }

  String _fieldLabel(PublishField field) => switch (field) {
    PublishField.title => _tr('Title', 'Название'),
    PublishField.description => _tr('Description', 'Описание'),
    PublishField.hashtags => _tr('Hashtags', 'Хэштеги'),
    PublishField.tags => _tr('YouTube tags', 'Теги YouTube'),
    PublishField.language => _tr('Language code', 'Код языка'),
    PublishField.visibility => _tr('Visibility', 'Видимость'),
    PublishField.cover => _tr('Cover image', 'Обложка'),
    PublishField.category => _tr('YouTube category', 'Категория YouTube'),
    PublishField.instagramCoverOffset => _tr(
      'Instagram cover position (ms)',
      'Позиция обложки Instagram (мс)',
    ),
    PublishField.instagramAiDisclosure => _tr(
      'Instagram AI content',
      'AI-контент Instagram',
    ),
  };

  Widget _metadataSection(bool busy) {
    final platform = _metadataPlatform;
    final fields = platform == null
        ? PublishField.values
        : PublishCapabilities.forDestination(platform).fields;
    return _section(_tr('Metadata', 'Метаданные'), [
      Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          ChoiceChip(
            label: Text(_tr('Common', 'Общие')),
            selected: platform == null,
            onSelected: busy
                ? null
                : (_) => _change(() => _metadataPlatform = null),
          ),
          for (final d in PublishDestination.values.where(
            (d) =>
                _draft.destinations.contains(d) &&
                d != PublishDestination.localFile,
          ))
            ChoiceChip(
              label: Text(_destinationLabel(d)),
              selected: platform == d,
              onSelected: busy
                  ? null
                  : (_) => _change(() => _metadataPlatform = d),
            ),
        ],
      ),
      for (final field in fields)
        Padding(
          key: ValueKey((platform, field, _revision)),
          padding: const EdgeInsets.only(top: 12),
          child: _metadataField(field, platform, busy),
        ),
    ]);
  }

  Widget _metadataField(
    PublishField field,
    PublishDestination? platform,
    bool busy,
  ) {
    final value = _draft.metadata.value(field, platform);
    final inherited =
        platform != null &&
        _draft.metadata.overrideFor(platform, field) == null;
    final label =
        platform == PublishDestination.instagramReels &&
            field == PublishField.description
        ? _tr('Caption', 'Подпись')
        : _fieldLabel(field);
    final Widget editor;
    switch (field) {
      case PublishField.hashtags:
        editor = _HashtagEditor(
          label: label,
          addLabel: _tr('Add hashtags', 'Добавить хэштеги'),
          pasteLabel: _tr('Paste hashtags', 'Вставить хэштеги'),
          value: value,
          enabled: !busy,
          onChanged: (text) => _update(field, text),
        );
      case PublishField.visibility:
      case PublishField.category:
      case PublishField.instagramAiDisclosure:
        final options = field == PublishField.instagramAiDisclosure
            ? {
                '': _tr('Choose an answer', 'Выберите ответ'),
                'true': _tr('Yes', 'Да'),
                'false': _tr('No', 'Нет'),
              }
            : field == PublishField.visibility
            ? {
                '': _tr('Empty', 'Пусто'),
                YouTubePrivacyStatus.privateVideo.name: _tr(
                  'Private',
                  'Приватное',
                ),
                YouTubePrivacyStatus.unlisted.name: _tr(
                  'Unlisted',
                  'По ссылке',
                ),
                YouTubePrivacyStatus.publicVideo.name: _tr(
                  'Public',
                  'Общедоступное',
                ),
              }
            : {
                '': _tr('Empty', 'Пусто'),
                'Gaming': _tr('Gaming', 'Игры'),
                'Entertainment': _tr('Entertainment', 'Развлечения'),
                'Education': _tr('Education', 'Образование'),
                'People & Blogs': _tr('People & Blogs', 'Люди и блоги'),
              };
        editor = InputDecorator(
          decoration: InputDecoration(labelText: label),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              value: options.containsKey(value) ? value : '',
              isExpanded: true,
              isDense: true,
              borderRadius: BorderRadius.circular(VexumiSpacing.radiusSm + 2),
              focusColor: Colors.transparent,
              onChanged: busy ? null : (text) => _update(field, text),
              items: [
                for (final option in options.entries)
                  DropdownMenuItem(
                    value: option.key,
                    child: Text(option.value),
                  ),
              ],
            ),
          ),
        );
      case PublishField.cover:
        editor = Row(
          children: [
            Expanded(
              child: Tooltip(
                message: value.isEmpty ? label : value,
                child: Text(value.isEmpty ? label : p.basename(value)),
              ),
            ),
            IconButton(
              tooltip: _tr('Choose cover', 'Выбрать обложку'),
              onPressed: busy
                  ? null
                  : () async {
                      final file = await openFile(
                        acceptedTypeGroups: const [
                          XTypeGroup(
                            label: 'Image',
                            extensions: ['jpg', 'jpeg', 'png', 'webp'],
                          ),
                        ],
                      );
                      if (mounted &&
                          file != null &&
                          _metadataPlatform == platform) {
                        _update(field, file.path);
                      }
                    },
              icon: const Icon(FluentIcons.image_20_regular),
            ),
            IconButton(
              tooltip: _tr('Clear cover', 'Очистить обложку'),
              onPressed: busy ? null : () => _update(field, ''),
              icon: const Icon(FluentIcons.dismiss_20_regular),
            ),
          ],
        );
      default:
        editor = TextFormField(
          key: ValueKey((field, _fieldRevisions[field])),
          initialValue: value,
          enabled: !busy,
          minLines: field == PublishField.description ? 3 : 1,
          maxLines: field == PublishField.description ? 6 : 1,
          decoration: InputDecoration(
            labelText: label,
            counterText: '${value.runes.length}',
            helperText:
                platform == PublishDestination.instagramReels &&
                    field == PublishField.description
                ? _tr(
                    'Up to 2200 characters including hashtags.',
                    'До 2200 символов вместе с хэштегами.',
                  )
                : field == PublishField.instagramCoverOffset
                ? _tr(
                    'Measured from the start of the exported MP4. Empty uses the first frame.',
                    'От начала экспортированного MP4. Пустое значение использует первый кадр.',
                  )
                : field == PublishField.tags
                ? _tr('Separate tags with commas.', 'Разделяйте теги запятыми.')
                : null,
          ),
          onChanged: (text) => _update(field, text),
        );
    }
    if (platform == null) return editor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        editor,
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              inherited
                  ? _tr('Inherited', 'Общее значение')
                  : value.isEmpty
                  ? _tr('Override · empty', 'Переопределение · пусто')
                  : _tr('Override', 'Переопределение'),
            ),
            if (!inherited)
              TextButton(
                onPressed: busy
                    ? null
                    : () {
                        _fieldRevisions.update(
                          field,
                          (revision) => revision + 1,
                          ifAbsent: () => 1,
                        );
                        _update(field, null);
                      },
                child: Text(_tr('Use common value', 'Вернуть общее значение')),
              ),
            if (inherited)
              TextButton(
                onPressed: busy ? null : () => _update(field, value),
                child: Text(_tr('Override', 'Переопределить')),
              ),
          ],
        ),
      ],
    );
  }
}

class _HashtagEditor extends StatefulWidget {
  const _HashtagEditor({
    required this.label,
    required this.addLabel,
    required this.pasteLabel,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });
  final String label;
  final String addLabel;
  final String pasteLabel;
  final String value;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  State<_HashtagEditor> createState() => _HashtagEditorState();
}

class _HashtagEditorState extends State<_HashtagEditor> {
  final _input = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _add(String text) {
    final tags = normalizePublishHashtags('${widget.value} $text');
    _input.clear();
    widget.onChanged(tags.join(' '));
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final tags = normalizePublishHashtags(widget.value);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${widget.label} · ${tags.length}'),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            for (final tag in tags)
              InputChip(
                key: ValueKey(tag),
                label: Text(tag),
                onDeleted: !widget.enabled
                    ? null
                    : () {
                        widget.onChanged(
                          tags.where((entry) => entry != tag).join(' '),
                        );
                        _focus.requestFocus();
                      },
              ),
          ],
        ),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _input,
                focusNode: _focus,
                enabled: widget.enabled,
                decoration: InputDecoration(
                  labelText: widget.addLabel,
                  hintText: '#video #studio',
                ),
                onEditingComplete: () => _add(_input.text),
              ),
            ),
            IconButton(
              tooltip: widget.addLabel,
              onPressed: widget.enabled ? () => _add(_input.text) : null,
              icon: const Icon(FluentIcons.add_20_regular),
            ),
            IconButton(
              tooltip: widget.pasteLabel,
              onPressed: widget.enabled
                  ? () async {
                      final text = (await Clipboard.getData('text/plain'))
                          ?.text;
                      if (mounted && text != null) _add(text);
                    }
                  : null,
              icon: const Icon(FluentIcons.clipboard_paste_20_regular),
            ),
          ],
        ),
      ],
    );
  }
}
