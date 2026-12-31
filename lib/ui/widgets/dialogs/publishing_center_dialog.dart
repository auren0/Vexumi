import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../data/sqlite_cache_service.dart';
import '../../../domain/models/project.dart';
import '../../../integrations/platform_integrations_service.dart';
import '../../../integrations/publish_queue.dart';
import '../../../integrations/verified_publish_media.dart';
import '../../../state/app_services_provider.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';
import 'export_dialog.dart';
import 'publish_media_preview.dart';
import 'publish_queue_view.dart';
import '../common/vexumi_controls.dart';
import '../instagram_account_controls.dart';

part 'publish_studio_library.dart';
part 'publish_studio_metadata.dart';
part 'publish_studio_delivery.dart';

enum _DeliveryChoice { send, schedule }

class PublishingCenterDialog extends ConsumerStatefulWidget {
  const PublishingCenterDialog({
    super.key,
    this.project,
    this.exportedPath,
    this.sourceProjectId,
  });

  final VideoProject? project;
  final String? exportedPath;
  final String? sourceProjectId;

  @override
  ConsumerState<PublishingCenterDialog> createState() =>
      _PublishingCenterDialogState();
}

class _PublishingCenterDialogState extends ConsumerState<PublishingCenterDialog>
    with WidgetsBindingObserver {
  late final VideoProject _project;
  late PublishDraft _draft;
  late final SqliteCacheService _cache;
  PublishDestination? _metadataPlatform;
  Timer? _watchFile;
  final _fieldRevisions = <PublishField, int>{};
  int _revision = 0;
  int _previewRevision = 0;
  bool _busy = false;
  PublishDestination? _activeDestination;
  bool _metadataReviewed = false;
  bool _checkingIdentity = false;
  String? _notice;

  bool get _isRu => ref.read(settingsProvider).language == AppLanguage.ru;
  String _tr(String en, String ru) => _isRu ? ru : en;
  PlatformIntegrationsNotifier get _publisher =>
      ref.read(platformIntegrationsProvider.notifier);
  PlatformIntegrationsState get _integrations =>
      ref.read(platformIntegrationsProvider);
  String _newId() => ref.read(projectProvider.notifier).newProjectId();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _project = widget.project ?? ref.read(projectProvider).project;
    _cache = ref.read(sqliteCacheProvider);
    _draft = _newDraft(filePath: widget.exportedPath ?? '');
    _watchFile = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _validateIdentity(hash: false),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchFile?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_validateIdentity());
  }

  PublishDraft _newDraft({String filePath = ''}) {
    final destination = _project.height > _project.width
        ? PublishDestination.youtubeShorts
        : PublishDestination.youtubeVideo;
    final suggested = _publisher.suggestMetadataForProject(
      _project,
      destination,
      isRu: _isRu,
    );
    final now = DateTime.now();
    return PublishDraft(
      id: _newId(),
      name: _project.name,
      sourceProjectId: widget.sourceProjectId ?? _project.id,
      createdAt: now,
      updatedAt: now,
      filePath: filePath,
      metadata: PublishMetadata(
        common: {
          PublishField.title: _project.name,
          PublishField.description: suggested.description
              .replaceFirst(RegExp(r'\n#[^\n]*$'), '')
              .trimRight(),
          PublishField.hashtags: normalizePublishHashtags(
            suggested.hashtags.join(' '),
          ).join(' '),
          PublishField.visibility: YouTubePrivacyStatus.privateVideo.name,
          PublishField.category: suggested.category,
        },
      ),
    );
  }

  Future<void> _validateIdentity({bool hash = true}) async {
    final draft = _draft;
    final media = draft.media;
    if (_checkingIdentity || _busy || media == null) return;
    _checkingIdentity = true;
    try {
      final stat = await File(draft.filePath).stat();
      final exists = stat.type == FileSystemEntityType.file;
      final same =
          exists &&
          stat.size == media.fingerprint.size &&
          stat.modified.microsecondsSinceEpoch ==
              media.fingerprint.modifiedUs &&
          (!hash || await media.matchesFile(draft.filePath));
      if (!mounted ||
          _busy ||
          _draft.id != draft.id ||
          _draft.media != media ||
          same) {
        return;
      }
      _invalidate(exists);
    } on FileSystemException {
      if (mounted && !_busy && _draft.id == draft.id && _draft.media == media) {
        _invalidate(false);
      }
    } finally {
      _checkingIdentity = false;
    }
  }

  void _invalidate(bool exists) => setState(() {
    _metadataReviewed = false;
    _draft = _draft.copyWith(
      preparation: exists
          ? PublishPreparation.fileChanged
          : PublishPreparation.missing,
    );
    _notice = null;
  });

  void _setPath(String path) => setState(() {
    _metadataReviewed = false;
    _draft = _draft.copyWith(
      filePath: path,
      preparation: PublishPreparation.unverified,
    );
    _notice = null;
  });

  Future<void> _chooseFile() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'MP4', extensions: ['mp4']),
      ],
    );
    if (mounted && file != null) _setPath(file.path);
  }

  Future<void> _export() async {
    final path = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ExportDialog(project: _project),
    );
    if (!mounted || path == null) return;
    _setPath(path);
    await _verify();
  }

  Future<void> _verify() async {
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final path = _draft.filePath;
      final artifact = await _publisher.verifyExportedMp4File(
        path,
        _project,
        PublishDestination.localFile,
        isRu: _isRu,
      );
      final exists = artifact.isValid || await File(path).exists();
      if (!mounted) return;
      setState(() {
        _previewRevision++;
        _draft = _draft.copyWith(
          preparation: artifact.isValid
              ? PublishPreparation.verified
              : exists
              ? PublishPreparation.invalid
              : PublishPreparation.missing,
          media: artifact.media,
        );
        _notice = artifact.validationErrors.isEmpty
            ? null
            : artifact.validationErrors.join(' ');
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  PlatformAccountStatus? _account(
    PublishDestination d,
    PlatformIntegrationsState state,
  ) => switch (d) {
    PublishDestination.youtubeVideo ||
    PublishDestination.youtubeShorts => state.youtube,
    PublishDestination.tiktok => state.tiktok,
    PublishDestination.instagramReels =>
      ref.read(instagramAccountViewProvider).value?.status,
    _ => null,
  };

  void _saveDraft({bool notify = true}) {
    final accounts = {..._draft.accountIds};
    for (final d in _draft.destinations) {
      if (_account(d, _integrations)?.userId case final String id) {
        accounts.putIfAbsent(d, () => id);
      }
    }
    final draft = _draft.copyWith(
      updatedAt: DateTime.now(),
      accountIds: accounts,
    );
    _cache.savePublishDraft(draft);
    setState(() {
      _draft = draft;
      if (notify) _notice = _tr('Draft saved.', 'Черновик сохранён.');
    });
  }

  Future<void> _openDraft(PublishDraft draft) async {
    setState(() {
      _draft = draft;
      _metadataPlatform = null;
      _metadataReviewed = false;
      _revision++;
      _notice = null;
      _busy = true;
    });
    try {
      if (draft.filePath.isEmpty) return;
      final exists = await File(draft.filePath).exists();
      final same =
          exists &&
          (draft.media == null ||
              await draft.media!.matchesFile(draft.filePath));
      if (!mounted || same) return;
      _invalidate(exists);
      _cache.savePublishDraft(_draft);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String detail, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(detail),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(_tr('Cancel', 'Отмена')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  String _destinationLabel(PublishDestination d) =>
      publishDestinationName(d, _isRu);

  void _update(PublishField field, String? value) => setState(() {
    _metadataReviewed = false;
    _draft = _draft.copyWith(
      metadata: _draft.metadata.withField(field, value, _metadataPlatform),
    );
  });

  void _change(VoidCallback fn) => setState(fn);

  void _replaceMetadata(PublishMetadata metadata) => setState(() {
    _metadataReviewed = false;
    _draft = _draft.copyWith(metadata: metadata);
    _revision++;
    _notice = _tr('Template applied.', 'Шаблон применён.');
  });

  @override
  Widget build(BuildContext context) {
    ref.watch(settingsProvider.select((state) => state.language));
    final integrations = ref.watch(platformIntegrationsProvider);
    if (_draft.destinations.contains(PublishDestination.instagramReels)) {
      ref.watch(instagramAccountViewProvider);
    }
    final colors = VexumiColors.of(context);
    final busy = _busy || integrations.isPublishing;
    final attentionJobs = publishJobsNeedingUser(
      ref.watch(publishQueueProvider).jobs,
    ).length;
    return PopScope(
      canPop: !busy,
      child: Dialog(
        insetPadding: const EdgeInsets.all(12),
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
          side: BorderSide(color: colors.border),
        ),
        child: SizedBox(
          width: 1100,
          height: 860,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
                child: Row(
                  children: [
                    Icon(
                      FluentIcons.cloud_arrow_up_20_regular,
                      color: colors.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _tr('Publish Studio', 'Студия публикации'),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: _tr('Close', 'Закрыть'),
                      onPressed: busy ? null : () => Navigator.pop(context),
                      icon: const Icon(FluentIcons.dismiss_20_regular),
                    ),
                  ],
                ),
              ),
              if (busy)
                const LinearProgressIndicator()
              else
                const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(14),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = constraints.maxWidth >= 800;
                      final left = wide
                          ? (constraints.maxWidth - 14) * .43
                          : constraints.maxWidth;
                      final right = wide
                          ? constraints.maxWidth - 14 - left
                          : constraints.maxWidth;
                      return Flex(
                        direction: wide ? Axis.horizontal : Axis.vertical,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(width: left, child: _mediaSection(busy)),
                          const SizedBox(width: 14, height: 14),
                          SizedBox(
                            width: right,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _platforms(integrations, busy),
                                const SizedBox(height: 12),
                                _metadataSection(busy),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (integrations.isPublishing && _busy)
                      OutlinedButton(
                        onPressed: _publisher.stopPublicationTransfer,
                        child: Text(
                          _tr(
                            'Stop local transfer',
                            'Остановить локальную передачу',
                          ),
                        ),
                      ),
                    OutlinedButton(
                      onPressed: () => showPublishQueueDialog(context),
                      child: Text(
                        attentionJobs == 0
                            ? _tr('Queue', 'Очередь')
                            : _tr(
                                'Queue · $attentionJobs need attention',
                                'Очередь · требуют внимания: $attentionJobs',
                              ),
                      ),
                    ),
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => _manageLibrary(templates: false),
                      child: Text(_tr('Drafts', 'Черновики')),
                    ),
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => _manageLibrary(templates: true),
                      child: Text(_tr('Templates', 'Шаблоны')),
                    ),
                    FilledButton(
                      onPressed: busy ? null : _saveDraft,
                      child: Text(_tr('Save draft', 'Сохранить черновик')),
                    ),
                  ],
                ),
              ),
              if (_notice != null ||
                  (integrations.isPublishing &&
                      integrations.publishStatusMessage != null))
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _notice ?? integrations.publishStatusMessage!,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _section(String heading, List<Widget> children) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border.all(color: VexumiColors.of(context).borderSubtle),
      borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
    ),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              heading,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    ),
  );

  Widget _mediaSection(bool busy) {
    final media = _draft.media;
    final preparation = switch (_draft.preparation) {
      PublishPreparation.unverified => _tr(
        'File needs verification.',
        'Файл нужно проверить.',
      ),
      PublishPreparation.verified => _tr('Verified MP4', 'MP4 проверен'),
      PublishPreparation.fileChanged => _tr(
        'File changed. Verify it again.',
        'Файл изменился. Проверьте его повторно.',
      ),
      PublishPreparation.missing => _tr(
        'File missing. Choose the MP4 again.',
        'Файл не найден. Выберите MP4 повторно.',
      ),
      PublishPreparation.invalid => _tr(
        'Invalid or unsupported MP4.',
        'Повреждённый или неподдерживаемый MP4.',
      ),
    };
    return _section(_tr('Exported media', 'Экспортированный файл'), [
      if (_draft.filePath.isNotEmpty)
        Tooltip(
          message: _draft.filePath,
          child: Text(p.basename(_draft.filePath)),
        ),
      Semantics(
        liveRegion: true,
        child: Text(
          _draft.filePath.isEmpty
              ? _tr(
                  'Choose an MP4 or export this project.',
                  'Выберите MP4 или экспортируйте проект.',
                )
              : preparation,
        ),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          OutlinedButton.icon(
            onPressed: busy ? null : _chooseFile,
            icon: const Icon(FluentIcons.folder_open_20_regular),
            label: Text(_tr('Choose MP4', 'Выбрать MP4')),
          ),
          if (_draft.filePath.isEmpty &&
              _project.clips.isNotEmpty &&
              _draft.sourceProjectId == (widget.sourceProjectId ?? _project.id))
            OutlinedButton(
              onPressed: busy ? null : _export,
              child: Text(_tr('Export project', 'Экспорт проекта')),
            ),
          if (_draft.filePath.isNotEmpty)
            FilledButton.tonal(
              onPressed: busy ? null : _verify,
              child: Text(_tr('Verify file', 'Проверить файл')),
            ),
        ],
      ),
      if (media != null && !busy) ...[
        const SizedBox(height: 12),
        PublishMediaPreview(
          key: ValueKey((
            _draft.id,
            _draft.filePath,
            media.fingerprint.sha256Hex,
            _previewRevision,
          )),
          path: _draft.filePath,
          media: media,
          isRu: _isRu,
        ),
        const SizedBox(height: 8),
        ..._measurements(media),
      ],
    ]);
  }

  List<Widget> _measurements(VerifiedPublishMedia media) {
    final unknown = _tr('Unknown', 'Не определено');
    final absent = _tr('None', 'Нет');
    String length(int? us) => us == null
        ? unknown
        : '${(us / 1000000).toStringAsFixed(3)} ${_tr('s', 'с')}';
    final values = {
      _tr(
        'Container',
        'Контейнер',
      ): '${media.container.toUpperCase()} · ${length(media.containerDurationUs)}',
      _tr('File size', 'Размер файла'):
          '${media.fingerprint.size} ${_tr('bytes', 'байт')}',
      _tr('Video stream', 'Видеопоток'):
          '${media.videoCodec ?? unknown} · ${length(media.videoDurationUs)}',
      _tr('Resolution', 'Разрешение'):
          '${media.width} × ${media.height} · ${media.aspectRatio}',
      'FPS': media.fpsNum == null || media.fpsDen == null
          ? unknown
          : '${(media.fpsNum! / media.fpsDen!).toStringAsFixed(3)} (${media.fpsNum}/${media.fpsDen})',
      _tr('Rotation', 'Поворот'): media.rotation == null
          ? absent
          : '${media.rotation!.toStringAsFixed(1)}°',
      _tr('Audio stream', 'Аудиопоток'): media.hasAudio
          ? '${media.audioCodec ?? unknown} · ${length(media.audioDurationUs)}'
          : absent,
      if (media.hasAudio) ...{
        _tr('Sample rate', 'Частота дискретизации'): media.sampleRate == null
            ? unknown
            : '${media.sampleRate} ${_tr('Hz', 'Гц')}',
        _tr('Channels', 'Каналы'): media.channels?.toString() ?? unknown,
      },
    };
    return [
      for (final item in values.entries)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: Text(item.key)),
              const SizedBox(width: 6),
              Flexible(child: Text(item.value)),
            ],
          ),
        ),
    ];
  }
}
