import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../data/sqlite_cache_service.dart';
import '../state/app_services_provider.dart';
import 'platform_integrations_service.dart';
import 'publish_scheduler.dart' show publishFreeSpaceProvider;
import 'verified_publish_media.dart';

final publishClockProvider = Provider<PublishClock>(
  (ref) => const SystemPublishClock(),
);

class PublishQueueState {
  const PublishQueueState({
    this.jobs = const [],
    this.paused = false,
    this.readOnly = false,
    this.loaded = false,
  });

  final List<PublishJob> jobs;
  final bool paused;
  final bool readOnly;
  final bool loaded;
}

typedef PublishJobResult = ({PublishJob? job, List<String> issues});

final publishQueueProvider =
    NotifierProvider<PublishQueueNotifier, PublishQueueState>(
      PublishQueueNotifier.new,
    );

/// Persistent queue of scheduled publications. It stores and validates jobs;
/// execution goes through the existing `executePublishOperation`.
class PublishQueueNotifier extends Notifier<PublishQueueState> {
  static const pausedSettingKey = 'publish.queue.paused';
  static final Random _random = Random.secure();

  SqliteCacheService get _cache => ref.read(sqliteCacheProvider);
  PublishClock get _clock => ref.read(publishClockProvider);
  PlatformIntegrationsNotifier get _publisher =>
      ref.read(platformIntegrationsProvider.notifier);

  @override
  PublishQueueState build() => _read();

  PublishQueueState _read() {
    final cache = _cache;
    if (!cache.isInitialized) return const PublishQueueState();
    return PublishQueueState(
      jobs: List.unmodifiable(cache.getPublishJobs()),
      paused: cache.getSetting(pausedSettingKey) == 'true',
      readOnly: cache.publishQueueReadOnly,
      loaded: true,
    );
  }

  void refresh() => state = _read();

  List<PublishJobEvent> history(String jobId) =>
      _cache.getPublishJobEvents(jobId);

  static String newId() {
    final time = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
    final random = List.generate(
      4,
      (_) => _random.nextInt(1 << 16).toRadixString(16).padLeft(4, '0'),
    ).join();
    return '$time-$random';
  }

  /// Validates and stores a new job. [metadata], [tiktok] and [instagram] are
  /// the values the user confirmed, exactly as for an immediate delivery.
  Future<PublishJobResult> enqueue({
    required PublishDraft draft,
    required PublishDestination destination,
    required PublishOperation operation,
    required PublishJobMode mode,
    required PublishSchedule schedule,
    required PublishMetadataDraft metadata,
    required bool isRu,
    TikTokPostOptions? tiktok,
    InstagramReelsOptions? instagram,
    MissedPolicy missedPolicy = const MissedPolicy.ask(),
    bool keepLocalCopy = false,
  }) async {
    if (_cache.publishQueueReadOnly) return _readOnlyResult(isRu);
    final snapshot = publishConfirmedMetadata(
      destination: destination,
      draftMetadata: draft.metadata,
      metadata: metadata,
      tiktok: tiktok,
      instagram: instagram,
    );
    final now = _clock.nowUtc();
    final issues = await _publisher.publishJobIssues(
      draft: draft,
      destination: destination,
      operation: operation,
      mode: mode,
      runAtUtc: schedule.instantUtc,
      nowUtc: now,
      snapshot: snapshot,
      isRu: isRu,
    );
    final media = draft.media;
    final accountId = _publisher.publishJobAccount(draft, destination);
    if (issues.isNotEmpty || media == null || accountId == null) {
      return (
        job: null,
        issues: issues.isNotEmpty
            ? issues
            : [isRu ? 'Подключите аккаунт.' : 'Connect the account.'],
      );
    }
    final id = newId();
    PublishLocalCopy? copy;
    if (keepLocalCopy && mode != PublishJobMode.reminder) {
      final made = await _makeLocalCopy(id, draft.filePath, media.fingerprint, isRu);
      if (made.issue != null) return (job: null, issues: [made.issue!]);
      copy = made.copy;
    }
    final job = PublishJob(
      id: id,
      draftId: draft.id,
      attemptId: newId(),
      destination: destination,
      operation: operation,
      accountId: accountId,
      mode: mode,
      schedule: schedule,
      state: PublishJobState.scheduled,
      filePath: draft.filePath,
      fingerprint: media.fingerprint,
      metadataSnapshot: snapshot,
      consentAt:
          mode != PublishJobMode.reminder &&
              (tiktok?.consent == true || instagram != null)
          ? now
          : null,
      missedPolicy: missedPolicy,
      // YouTube receives the file now and publishes it at the scheduled time.
      nextRunUtc: mode == PublishJobMode.platformScheduled ? now : null,
      localCopy: copy,
      createdAt: now,
      updatedAt: now,
    );
    var stored = false;
    try {
      _cache.savePublishDraft(draft);
      final saved = _cache.savePublishJob(
        job,
        expectedRevision: 0,
        event: PublishJobEvent(
          jobId: job.id,
          at: now,
          to: job.state,
          reason: 'created',
        ),
      );
      stored = true;
      return (job: saved, issues: const <String>[]);
    } on PublishJobDuplicate {
      return (
        job: null,
        issues: [
          isRu
              ? 'Это видео уже стоит в очереди для этого аккаунта и платформы.'
              : 'This video is already queued for this account and platform.',
        ],
      );
    } finally {
      if (!stored && copy != null) _deleteCopy(copy.path);
      refresh();
    }
  }

  /// Folder of job-owned MP4 copies inside the app data folder.
  String? get localCopyDirectory {
    final root = _cache.cacheRootPath;
    return root == null ? null : p.join(root, 'publish-copies');
  }

  /// Copies the confirmed MP4 and accepts the copy only when its SHA-256 and
  /// size equal the confirmed fingerprint and the source did not change.
  Future<({PublishLocalCopy? copy, String? issue})> _makeLocalCopy(
    String jobId,
    String source,
    PublishFileFingerprint confirmed,
    bool isRu,
  ) async {
    String tr(String en, String ru) => isRu ? ru : en;
    final directory = localCopyDirectory;
    if (directory == null) {
      return (copy: null, issue: tr('App data folder is unavailable.', 'Папка данных приложения недоступна.'));
    }
    final free = ref.read(publishFreeSpaceProvider)(_cache.cacheRootPath!);
    final required = confirmed.size + 256 * 1024 * 1024;
    if (free != null && free < required) {
      return (
        copy: null,
        issue: tr(
          'Free at least ${(required / (1 << 20)).ceil()} MB for the MP4 copy.',
          'Освободите не менее ${(required / (1 << 20)).ceil()} МБ для копии MP4.',
        ),
      );
    }
    final target = p.join(directory, '$jobId.mp4');
    final partial = '$target.partial';
    try {
      await Directory(directory).create(recursive: true);
      final before = await File(source).stat();
      await File(source).copy(partial);
      final copied = await PublishFileFingerprint.read(partial);
      final after = await File(source).stat();
      if (copied.sha256Hex != confirmed.sha256Hex ||
          copied.size != confirmed.size ||
          before.size != confirmed.size ||
          before.modified.microsecondsSinceEpoch != confirmed.modifiedUs ||
          after.modified != before.modified ||
          after.size != before.size) {
        _deleteCopy(partial);
        return (
          copy: null,
          issue: tr(
            'The MP4 changed while it was copied. Verify it again.',
            'MP4 изменился во время копирования. Проверьте его снова.',
          ),
        );
      }
      await File(partial).rename(target);
      final stored = await PublishFileFingerprint.read(target);
      if (stored.sha256Hex != confirmed.sha256Hex) {
        _deleteCopy(target);
        throw FileSystemException('Copy verification failed', target);
      }
      return (copy: PublishLocalCopy(target, stored), issue: null);
    } on FileSystemException catch (error) {
      _deleteCopy(partial);
      return (
        copy: null,
        issue: tr(
          'Could not copy the MP4: ${error.message}',
          'Не удалось скопировать MP4: ${error.message}',
        ),
      );
    }
  }

  /// Removes copies no active job owns, for example after a crash between
  /// copying and saving. Only files in [localCopyDirectory] are touched.
  void cleanupLocalCopies() {
    final directory = localCopyDirectory;
    if (directory == null || _cache.publishQueueReadOnly) return;
    final owned = {
      for (final job in _cache.getPublishJobs())
        if (!job.state.isTerminal && job.localCopy != null)
          p.normalize(job.localCopy!.path).toLowerCase(),
    };
    try {
      final folder = Directory(directory);
      if (!folder.existsSync()) return;
      for (final entry in folder.listSync(followLinks: false)) {
        if (entry is File &&
            !owned.contains(p.normalize(entry.path).toLowerCase())) {
          _deleteCopy(entry.path);
        }
      }
    } on FileSystemException {
      // A locked copy is removed on a later start.
    }
  }

  void _deleteCopy(String path) {
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Left for cleanupLocalCopies.
    }
  }

  /// Replaces the confirmed content of an editable job and validates it again.
  Future<PublishJobResult> updateContent(
    String jobId, {
    required PublishDraft draft,
    required PublishMetadataDraft metadata,
    required bool isRu,
    TikTokPostOptions? tiktok,
    InstagramReelsOptions? instagram,
  }) async {
    final job = _job(jobId);
    final blocked = _editIssue(job, isRu);
    if (blocked != null) return (job: null, issues: [blocked]);
    final media = draft.media;
    if (draft.id != job.draftId ||
        media == null ||
        media.fingerprint.sha256Hex != job.fingerprint.sha256Hex ||
        _publisher.publishJobAccount(draft, job.destination) != job.accountId) {
      return (
        job: null,
        issues: [
          isRu
              ? 'Видео или аккаунт отличаются от запланированных. Создайте новое задание.'
              : 'The video or account differs from the queued job. Create a new job.',
        ],
      );
    }
    final snapshot = publishConfirmedMetadata(
      destination: job.destination,
      draftMetadata: draft.metadata,
      metadata: metadata,
      tiktok: tiktok,
      instagram: instagram,
    );
    final now = _clock.nowUtc();
    final issues = await _publisher.publishJobIssues(
      draft: draft,
      destination: job.destination,
      operation: job.operation,
      mode: job.mode,
      runAtUtc: job.schedule.instantUtc,
      nowUtc: now,
      snapshot: snapshot,
      isRu: isRu,
    );
    if (issues.isNotEmpty) return (job: null, issues: issues);
    _cache.savePublishDraft(draft);
    final saved = transition(
      job,
      job.state == PublishJobState.paused
          ? PublishJobState.paused
          : PublishJobState.scheduled,
      'contentEdited',
      change: (current) => current.copyWith(
        metadataSnapshot: snapshot,
        consentAt: tiktok?.consent == true || instagram != null ? now : null,
        clearError: true,
      ),
    );
    return (job: saved, issues: const <String>[]);
  }

  PublishJobResult reschedule(
    String jobId,
    PublishSchedule schedule, {
    MissedPolicy? missedPolicy,
    required bool isRu,
  }) {
    final job = _job(jobId);
    final blocked = job.state == PublishJobState.due
        ? _attemptIssue(job, isRu)
        : _editIssue(job, isRu);
    if (blocked != null) return (job: null, issues: [blocked]);
    if (!schedule.instantUtc.isAfter(
      _clock.nowUtc().add(const Duration(minutes: 1)),
    )) {
      return (
        job: null,
        issues: [
          isRu
              ? 'Выберите время минимум на минуту позже текущего.'
              : 'Choose a time at least one minute ahead.',
        ],
      );
    }
    final saved = transition(
      job,
      job.state == PublishJobState.paused
          ? PublishJobState.paused
          : PublishJobState.scheduled,
      'rescheduled',
      change: (current) => current.copyWith(
        schedule: schedule,
        missedPolicy: missedPolicy,
        nextRunUtc: current.mode == PublishJobMode.platformScheduled
            ? _clock.nowUtc()
            : null,
        clearNextRun: current.mode != PublishJobMode.platformScheduled,
        clearError: true,
      ),
    );
    return (job: saved, issues: const <String>[]);
  }

  /// Returns a job that needed attention to its schedule once the cause is
  /// fixed (account, file, space). Its time must still be ahead.
  PublishJobResult restoreJob(String jobId, {required bool isRu}) {
    final job = _job(jobId);
    if (job.state != PublishJobState.needsAttention ||
        job.attention == PublishJobAttention.reconciliation) {
      return (
        job: null,
        issues: [
          isRu
              ? 'Вернуть в расписание можно только задание, ожидающее исправления.'
              : 'Only a job that waits for a fix can return to the schedule.',
        ],
      );
    }
    final blocked = _attemptIssue(job, isRu);
    if (blocked != null) return (job: null, issues: [blocked]);
    final now = _clock.nowUtc();
    final lead = job.mode == PublishJobMode.platformScheduled
        ? publishPlatformLead
        : const Duration(minutes: 1);
    if (job.schedule.instantUtc.difference(now) < lead) {
      return (
        job: null,
        issues: [
          isRu
              ? 'Время публикации прошло. Перенесите задание или опубликуйте сейчас.'
              : 'The publication time has passed. Reschedule or publish now.',
        ],
      );
    }
    final saved = transition(
      job,
      PublishJobState.scheduled,
      'restored',
      change: (current) => current.copyWith(
        nextRunUtc: current.mode == PublishJobMode.platformScheduled
            ? now
            : null,
        clearNextRun: current.mode != PublishJobMode.platformScheduled,
        reconcileChecks: 0,
        clearError: true,
      ),
    );
    return (job: saved, issues: const <String>[]);
  }

  PublishJob pauseJob(String jobId) =>
      transition(_job(jobId), PublishJobState.paused, 'paused');

  PublishJob resumeJob(String jobId) {
    final job = _job(jobId);
    if (job.state != PublishJobState.paused) {
      throw StateError('Job $jobId is not paused');
    }
    return transition(job, PublishJobState.scheduled, 'resumed');
  }

  /// Before start the job is cancelled. During a transfer only cancellation is
  /// requested: the attempt decides whether the result must be reconciled.
  PublishJob cancelJob(String jobId) {
    final job = _job(jobId);
    return transition(
      job,
      job.state == PublishJobState.running
          ? PublishJobState.cancelRequested
          : PublishJobState.cancelled,
      'cancelled',
    );
  }

  PublishJob skipJob(String jobId) =>
      transition(_job(jobId), PublishJobState.skipped, 'skipped');

  /// A reminder the user published by hand.
  PublishJob completeReminder(String jobId) {
    final job = _job(jobId);
    if (job.mode != PublishJobMode.reminder) {
      throw StateError('Job $jobId is not a reminder');
    }
    return transition(job, PublishJobState.manuallyCompleted, 'completed');
  }

  /// Runs a failed job again now. Allowed only when its attempt created no
  /// remote state, so a repeat can never publish the video twice.
  PublishJobResult retryNow(String jobId, {required bool isRu}) {
    final job = _job(jobId);
    if (job.state != PublishJobState.failed &&
        !(job.state == PublishJobState.needsAttention &&
            job.attention != PublishJobAttention.reconciliation)) {
      return (
        job: null,
        issues: [
          isRu
              ? 'Повтор доступен только после безопасной ошибки.'
              : 'Retry is available only after a safe failure.',
        ],
      );
    }
    final blocked = _attemptIssue(job, isRu);
    if (blocked != null) return (job: null, issues: [blocked]);
    final attempt = _cache.getPublishAttempt(job.attemptId);
    final now = _clock.nowUtc();
    try {
      final saved = transition(
        job,
        PublishJobState.due,
        'retryRequested',
        change: (current) => current.copyWith(
          attemptId: attempt == null ? null : newId(),
          retryCount: 0,
          nextRunUtc: now,
          clearError: true,
        ),
      );
      return (job: saved, issues: const <String>[]);
    } on PublishJobDuplicate {
      return (
        job: null,
        issues: [
          isRu
              ? 'Это видео уже стоит в очереди для этого аккаунта и платформы.'
              : 'This video is already queued for this account and platform.',
        ],
      );
    }
  }

  void pauseQueue() => _setPaused(true);
  void resumeQueue() => _setPaused(false);

  void _setPaused(bool paused) {
    if (_cache.publishQueueReadOnly) throw const PublishQueueReadOnly();
    _cache.saveSetting(pausedSettingKey, paused ? 'true' : 'false');
    refresh();
  }

  PublishJob _job(String id) =>
      _cache.getPublishJob(id) ?? (throw StateError('Unknown job $id'));

  String? _editIssue(PublishJob job, bool isRu) {
    if (!job.state.editable) {
      return isRu
          ? 'Задание уже выполняется или завершено.'
          : 'The job is already running or finished.';
    }
    return _attemptIssue(job, isRu);
  }

  /// A job whose attempt already reached the platform must be reconciled.
  String? _attemptIssue(PublishJob job, bool isRu) {
    final attempt = _cache.getPublishAttempt(job.attemptId);
    if (attempt != null && attempt.blocksNewDelivery) {
      return isRu
          ? 'Платформа уже получила данные. Сначала проверьте статус.'
          : 'The platform already received data. Check the status first.';
    }
    return null;
  }

  PublishJobResult _readOnlyResult(bool isRu) => (
    job: null,
    issues: [
      isRu
          ? 'Очередь создана более новой версией Vexumi и доступна только для чтения.'
          : 'The queue was created by a newer Vexumi version and is read-only.',
    ],
  );

  /// Validated, persisted state change with a history event. Used by the
  /// queue actions and by the scheduler; throws on an invalid transition.
  PublishJob transition(
    PublishJob job,
    PublishJobState to,
    String reason, {
    PublishJobAttention? attention,
    String? message,
    PublishJob Function(PublishJob)? change,
  }) {
    if (!canTransitionPublishJob(job.state, to)) {
      throw StateError('Job ${job.id}: ${job.state.name} -> ${to.name}');
    }
    final now = _clock.nowUtc();
    final changed = change?.call(job) ?? job;
    final copy = to.isTerminal ? changed.localCopy : null;
    final next = changed.copyWith(
      state: to,
      attention: attention,
      clearAttention: attention == null,
      clearLocalCopy: copy != null,
      updatedAt: now,
    );
    try {
      final saved = _cache.savePublishJob(
        next,
        expectedRevision: job.revision,
        event: PublishJobEvent(
          jobId: job.id,
          at: now,
          from: job.state,
          to: to,
          reason: reason,
          attention: attention,
          message: message,
        ),
      );
      // The finished job no longer needs its copy; a retry uses the source.
      if (copy != null) _deleteCopy(copy.path);
      return saved;
    } finally {
      refresh();
    }
  }
}
