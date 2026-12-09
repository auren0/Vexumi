import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../core/l10n/app_localizations.dart';
import '../data/sqlite_cache_service.dart';
import '../state/app_services_provider.dart';
import '../state/settings_provider.dart';
import 'platform_integrations_service.dart';
import 'publish_queue.dart';
import 'publish_time_zones.dart';

final publishTimeZonesProvider = Provider<PublishTimeZones?>(
  (ref) => PublishTimeZones.instance,
);

/// Free bytes for the volume of [directory], or null when unknown.
typedef PublishFreeSpace = int? Function(String directory);

final publishFreeSpaceProvider = Provider<PublishFreeSpace>(
  (ref) => windowsFreeSpace,
);

int? windowsFreeSpace(String directory) {
  if (!Platform.isWindows) return null;
  try {
    final getFree = DynamicLibrary.open('kernel32.dll').lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
    >('GetDiskFreeSpaceExW');
    return using((arena) {
      final available = arena<Uint64>();
      final ok = getFree(
        directory.toNativeUtf16(allocator: arena),
        available,
        nullptr,
        nullptr,
      );
      return ok == 0 ? null : available.value;
    });
  } on Object {
    return null;
  }
}

class PublishSchedulerState {
  const PublishSchedulerState({
    this.active = false,
    this.readOnly = false,
    this.runningJobId,
    this.lastTickUtc,
  });

  /// This process owns the scheduler and executes due jobs.
  final bool active;

  /// Another running Vexumi owns the scheduler, or the queue schema is newer.
  final bool readOnly;
  final String? runningJobId;
  final DateTime? lastTickUtc;
}

/// Tests drive the scheduler with explicit ticks instead of timers.
final publishSchedulerAutoTickProvider = Provider<bool>((ref) => true);

final publishSchedulerProvider =
    NotifierProvider<PublishScheduler, PublishSchedulerState>(
      PublishScheduler.new,
    );

typedef _Issue = ({PublishJobAttention attention, String message});

/// Executes queued publications while the application runs. It never starts
/// a second publishing mechanism: every delivery and status check goes through
/// `executePublishOperation`, and only one transfer runs at a time.
class PublishScheduler extends Notifier<PublishSchedulerState> {
  /// A job that becomes due later than this after its time is "missed".
  static const grace = Duration(minutes: 10);
  static const lease = Duration(minutes: 2);
  static const leaseRenewal = Duration(seconds: 30);
  static const idleTick = Duration(seconds: 60);
  static const clockTolerance = Duration(minutes: 2);
  static const reconcileInterval = Duration(minutes: 1);
  static const maxReconcileChecks = 3;
  static const preflightWindow = Duration(hours: 24);
  static const preflightEvery = Duration(minutes: 30);

  static const platformLead = publishPlatformLead;
  static const youtubeRecheck = Duration(minutes: 10);
  static const youtubeVerifyDelay = Duration(minutes: 2);
  static const youtubeGiveUp = Duration(hours: 1);
  static const tiktokRateLimitWait = Duration(seconds: 60);

  final String instanceId = PublishQueueNotifier.newId();
  final Map<String, DateTime> _preflighted = {};
  RandomAccessFile? _lock;
  Timer? _timer;
  DateTime? _lastWall;
  Duration _lastMonotonic = Duration.zero;
  bool _ticking = false;
  bool _resumed = false;
  Future<void>? _running;

  SqliteCacheService get _cache => ref.read(sqliteCacheProvider);
  PublishClock get _clock => ref.read(publishClockProvider);
  PublishQueueNotifier get _queue => ref.read(publishQueueProvider.notifier);
  PlatformIntegrationsNotifier get _publisher =>
      ref.read(platformIntegrationsProvider.notifier);
  bool get _isRu => ref.read(settingsProvider).language == AppLanguage.ru;
  String _tr(String en, String ru) => _isRu ? ru : en;

  @override
  PublishSchedulerState build() {
    ref.onDispose(halt);
    return const PublishSchedulerState();
  }

  /// Starts executing the queue in this process. One running Vexumi owns the
  /// scheduler through an OS file lock that is released even after a crash.
  bool start() {
    if (_lock != null) return true;
    final cache = _cache;
    if (!cache.isInitialized || cache.publishQueueReadOnly) {
      state = PublishSchedulerState(readOnly: cache.isInitialized);
      return false;
    }
    RandomAccessFile? handle;
    try {
      handle = File(
        p.join(cache.cacheRootPath!, 'publish-scheduler.lock'),
      ).openSync(mode: FileMode.append);
      handle.lockSync(FileLock.exclusive);
    } on FileSystemException {
      handle?.closeSync();
      state = const PublishSchedulerState(readOnly: true);
      return false;
    }
    _lock = handle;
    _lastWall = _clock.nowUtc();
    _lastMonotonic = _clock.monotonic();
    state = const PublishSchedulerState(active: true);
    _recover(_lastWall!);
    _queue.cleanupLocalCopies();
    _recheckTimeZones();
    _queue.refresh();
    _arm(Duration.zero);
    return true;
  }

  /// Stops scheduling. A running transfer is asked to stop; its attempt keeps
  /// what is needed for a status check after the next start.
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    final running = _running;
    if (running != null) {
      _publisher.stopPublicationTransfer();
      await running.timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    _releaseLock();
    if (ref.mounted) state = const PublishSchedulerState();
  }

  /// `suspend`, `resume` or `timeChanged` from the Windows runner.
  void onSystemEvent(String event) {
    if (_lock == null) return;
    if (event == 'resume') _resumed = true;
    if (event != 'suspend') _arm(Duration.zero);
  }

  /// Runs one scheduling pass now. Exposed for tests and system events.
  Future<void> tick() => _tick();

  /// Completes when the current delivery, if any, has finished.
  Future<void> idle() async {
    while (_running != null) {
      await _running;
    }
  }

  /// Synchronous stop for widget and provider disposal: no new ticks, the
  /// lock is released and a running transfer is asked to stop.
  void halt() {
    _timer?.cancel();
    _timer = null;
    if (_running != null && ref.mounted) _publisher.stopPublicationTransfer();
    _releaseLock();
  }

  void _releaseLock() {
    final lock = _lock;
    _lock = null;
    try {
      lock?.closeSync();
    } on FileSystemException {
      // The OS releases the lock with the handle.
    }
  }

  void _arm(Duration delay) {
    if (_lock == null || !ref.read(publishSchedulerAutoTickProvider)) return;
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(_tick()));
  }

  Duration _nextDelay(DateTime now) {
    var delay = idleTick;
    for (final job in _cache.getPublishJobs()) {
      final waiting = switch (job.state) {
        PublishJobState.scheduled ||
        PublishJobState.waitingRetry ||
        PublishJobState.platformScheduled => true,
        PublishJobState.needsAttention =>
          job.attention == PublishJobAttention.reconciliation &&
              job.nextRunUtc != null,
        _ => false,
      };
      if (!waiting) continue;
      final until = job.runAtUtc.difference(now);
      if (until < delay) delay = until;
    }
    return delay < const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : delay;
  }

  Future<void> _tick() async {
    if (_ticking || _lock == null) return;
    _ticking = true;
    try {
      // Accounts must be loaded before authorization and status checks.
      await _publisher.credentialsLoaded;
      if (_lock == null || !ref.mounted) return;
      final now = _clock.nowUtc();
      final elapsed = _clock.monotonic();
      final last = _lastWall;
      var clockChanged = false;
      if (last != null) {
        final drift = now.difference(last.add(elapsed - _lastMonotonic));
        // After sleep the wall clock legitimately ran ahead of this process.
        clockChanged = drift.abs() > clockTolerance && !_resumed;
      }
      _resumed = false;
      _lastWall = now;
      _lastMonotonic = elapsed;
      for (final job in _cache.getPublishJobs()) {
        _guard(() => _promote(job, now, clockChanged: clockChanged));
      }
      await _verifyPlatformScheduled(now);
      await _preflightUpcoming(now);
      final paused =
          _cache.getSetting(PublishQueueNotifier.pausedSettingKey) == 'true';
      final next = paused || _running != null ? null : _nextRunnable(now);
      if (next != null && !_publisher.publicationState.isPublishing) {
        _running = _run(next).whenComplete(() => _running = null);
      }
      if (ref.mounted) {
        state = PublishSchedulerState(
          active: true,
          runningJobId: state.runningJobId,
          lastTickUtc: now,
        );
      }
    } finally {
      _ticking = false;
      if (_lock != null) _arm(_nextDelay(_clock.nowUtc()));
    }
  }

  /// A user action between reading and writing a job wins; the job is looked
  /// at again on the next tick.
  void _guard(void Function() body) {
    try {
      body();
    } on PublishJobConflict {
      // Changed concurrently.
    } on PublishJobDuplicate {
      // Another active job reserves the video.
    }
  }

  void _promote(PublishJob job, DateTime now, {required bool clockChanged}) {
    if (job.state != PublishJobState.scheduled &&
        job.state != PublishJobState.waitingRetry) {
      return;
    }
    if (job.mode == PublishJobMode.platformScheduled &&
        job.state == PublishJobState.scheduled &&
        job.schedule.instantUtc.difference(now) < platformLead) {
      _missed(job, now);
      return;
    }
    if (job.runAtUtc.isAfter(now)) return;
    if (clockChanged) {
      _queue.transition(
        job,
        PublishJobState.needsAttention,
        'clockChanged',
        attention: PublishJobAttention.clockChanged,
        message: _tr(
          'The system clock changed. Confirm the publication time.',
          'Системное время изменилось. Подтвердите время публикации.',
        ),
      );
      return;
    }
    if (job.mode == PublishJobMode.reminder) {
      _queue.transition(job, PublishJobState.due, 'reminderDue');
      return;
    }
    if (now.difference(job.runAtUtc) > grace &&
        job.mode != PublishJobMode.platformScheduled) {
      _missed(job, now);
      return;
    }
    _queue.transition(job, PublishJobState.due, 'due');
  }

  /// Applies the job's missed policy. Late publications never start without
  /// the user unless the policy explicitly allows the delay.
  void _missed(PublishJob job, DateTime now) {
    final late = now.difference(job.schedule.instantUtc);
    final policy = job.missedPolicy;
    if (policy.kind == MissedPolicyKind.skip &&
        canTransitionPublishJob(job.state, PublishJobState.skipped)) {
      _queue.transition(job, PublishJobState.skipped, 'missed');
    } else if (policy.kind == MissedPolicyKind.runIfWithin &&
        job.mode != PublishJobMode.platformScheduled &&
        late <= policy.window) {
      _queue.transition(job, PublishJobState.due, 'missedWithinWindow');
    } else {
      _queue.transition(
        job,
        PublishJobState.needsAttention,
        'missed',
        attention: PublishJobAttention.missed,
        message: _tr(
          'The scheduled time passed while Vexumi was not running or the computer was asleep.',
          'Время публикации прошло, пока Vexumi был закрыт или компьютер спал.',
        ),
      );
    }
  }

  PublishJob? _nextRunnable(DateTime now) {
    final jobs = _cache.getPublishJobs();
    for (final job in jobs) {
      if (job.state == PublishJobState.due &&
          job.mode != PublishJobMode.reminder) {
        return job;
      }
    }
    for (final job in jobs) {
      if (job.state == PublishJobState.needsAttention &&
          job.attention == PublishJobAttention.reconciliation &&
          job.reconcileChecks < maxReconcileChecks &&
          job.nextRunUtc != null &&
          !job.nextRunUtc!.isAfter(now)) {
        return job;
      }
    }
    return null;
  }

  void _recover(DateTime now) {
    for (final job in _cache.getPublishJobs()) {
      _guard(() => _recoverJob(job, now));
    }
  }

  void _recoverJob(PublishJob job, DateTime now) {
    final lease = _cache.publishJobLease(job.id);
    if (lease.owner != null) {
      // This process holds the scheduler lock, so the owner has exited.
      _cache.releasePublishJobLease(job.id, lease.owner!);
    }
    if (job.state == PublishJobState.running ||
        job.state == PublishJobState.cancelRequested) {
      final attempt = _cache.getPublishAttempt(job.attemptId);
      if (attempt != null && attempt.blocksNewDelivery) {
        _queue.transition(
          job,
          PublishJobState.needsAttention,
          'recovered',
          attention: PublishJobAttention.reconciliation,
          change: (current) => current.copyWith(nextRunUtc: now),
        );
        return;
      }
      if (job.state == PublishJobState.cancelRequested) {
        _queue.transition(job, PublishJobState.cancelled, 'recovered');
        return;
      }
      job = _queue.transition(job, PublishJobState.due, 'recovered');
    }
    if (job.state == PublishJobState.due &&
        job.mode != PublishJobMode.reminder &&
        (job.mode == PublishJobMode.platformScheduled
            ? job.schedule.instantUtc.difference(now) < platformLead
            : now.difference(job.runAtUtc) > grace)) {
      _missed(job, now);
    }
  }

  void _recheckTimeZones() {
    final zones = ref.read(publishTimeZonesProvider);
    if (zones == null) return;
    for (final job in _cache.getPublishJobs()) {
      if (job.state != PublishJobState.scheduled &&
          job.state != PublishJobState.paused) {
        continue;
      }
      final current = currentInstantFor(zones, job.schedule);
      // Wall times are kept to the second.
      if (current == null ||
          current.difference(job.schedule.instantUtc).abs() <
              const Duration(seconds: 1)) {
        continue;
      }
      _guard(() => _queue.transition(
        job,
        PublishJobState.needsAttention,
        'timeZoneChanged',
        attention: PublishJobAttention.timeZoneChanged,
        message: _tr(
          'Time zone rules changed: ${job.schedule.wallTime} in ${job.schedule.timeZoneId} is now ${current.toIso8601String()}. Choose which time to keep.',
          'Правила часового пояса изменились: ${job.schedule.wallTime} в ${job.schedule.timeZoneId} теперь соответствует ${current.toIso8601String()}. Выберите, какое время сохранить.',
        ),
      ));
    }
  }

  Future<void> _preflightUpcoming(DateTime now) async {
    for (final job in _cache.getPublishJobs()) {
      if (job.state != PublishJobState.scheduled ||
          job.mode == PublishJobMode.reminder ||
          job.runAtUtc.difference(now) > preflightWindow) {
        continue;
      }
      final last = _preflighted[job.id];
      if (last != null && now.difference(last) < preflightEvery) continue;
      _preflighted[job.id] = now;
      final issue = await _checkFileAndAccount(job);
      final current = _cache.getPublishJob(job.id);
      if (issue == null ||
          current == null ||
          current.state != PublishJobState.scheduled) {
        continue;
      }
      _queue.transition(
        current,
        PublishJobState.needsAttention,
        'preflight',
        attention: issue.attention,
        message: issue.message,
      );
    }
  }

  Future<_Issue?> _checkFileAndAccount(PublishJob job) async {
    final draft = _draft(job);
    final media = draft?.media;
    if (draft == null ||
        media == null ||
        media.fingerprint.sha256Hex != job.fingerprint.sha256Hex) {
      return (
        attention: PublishJobAttention.fileChanged,
        message: _tr(
          'The draft no longer has the confirmed MP4. Verify it again.',
          'В черновике больше нет подтверждённого MP4. Проверьте его снова.',
        ),
      );
    }
    // The job's own copy, when kept, replaces the original file.
    final path = job.localCopy?.path ?? draft.filePath;
    final expected = job.localCopy?.fingerprint ?? media.fingerprint;
    try {
      final stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file) {
        return (
          attention: PublishJobAttention.fileMissing,
          message: _tr('The MP4 is missing: $path', 'MP4 отсутствует: $path'),
        );
      }
      if (stat.size != expected.size ||
          stat.modified.microsecondsSinceEpoch != expected.modifiedUs) {
        return (
          attention: PublishJobAttention.fileChanged,
          message: _tr(
            'The MP4 changed after confirmation. Verify it again.',
            'MP4 изменён после подтверждения. Проверьте его снова.',
          ),
        );
      }
    } on FileSystemException {
      return (
        attention: PublishJobAttention.fileMissing,
        message: _tr('The MP4 is missing: $path', 'MP4 отсутствует: $path'),
      );
    }
    final authorization = await _publisher.publishJobAuthorization(job);
    if (authorization != null) {
      return (
        attention: authorization,
        message: authorization == PublishJobAttention.configuration
            ? _tr('An Instagram OAuth broker is required.', 'Требуется Instagram OAuth broker.')
            : _tr(
                'Reconnect the confirmed account or restore its permissions.',
                'Переподключите подтверждённый аккаунт или восстановите его разрешения.',
              ),
      );
    }
    return null;
  }

  Future<_Issue?> _preflight(PublishJob job, DateTime now) async {
    if ((job.operation == PublishOperation.tiktokDirectPost ||
            job.operation == PublishOperation.instagramReels) &&
        job.consentAt == null) {
      return (
        attention: PublishJobAttention.validation,
        message: _tr('Confirm the post again.', 'Подтвердите публикацию снова.'),
      );
    }
    final fileOrAccount = await _checkFileAndAccount(job);
    if (fileOrAccount != null) return fileOrAccount;
    final root = _cache.cacheRootPath;
    if (root != null) {
      final free = ref.read(publishFreeSpaceProvider)(root);
      final size = job.fingerprint.size;
      final required = size + size ~/ 10 + 256 * 1024 * 1024;
      if (free != null && free < required) {
        return (
          attention: PublishJobAttention.insufficientSpace,
          message: _tr(
            'Free at least ${(required / (1 << 20)).ceil()} MB for the transfer copy.',
            'Освободите не менее ${(required / (1 << 20)).ceil()} МБ для копии на время отправки.',
          ),
        );
      }
    }
    if (job.destination == PublishDestination.instagramReels) {
      final quota = await _publisher.instagramPublishingQuota(job.accountId);
      if (quota.authorization) {
        return (
          attention: PublishJobAttention.authorization,
          message: _tr('Reconnect the Instagram account.', 'Переподключите аккаунт Instagram.'),
        );
      }
      if (quota.used != null &&
          quota.total != null &&
          quota.used! >= quota.total!) {
        return (
          attention: PublishJobAttention.quota,
          message: _tr(
            'Instagram allows ${quota.total} API posts per 24 hours. Choose a later time.',
            'Instagram разрешает ${quota.total} публикаций через API за 24 часа. Выберите более позднее время.',
          ),
        );
      }
    }
    return null;
  }

  PublishDraft? _draft(PublishJob job) {
    for (final draft in _cache.getPublishDrafts()) {
      if (draft.id == job.draftId) return draft;
    }
    return null;
  }

  Future<void> _run(PublishJob candidate) async {
    final started = _clock.nowUtc();
    if (!_cache.tryLeasePublishJob(
      candidate.id,
      instanceId,
      nowUtc: started,
      untilUtc: started.add(lease),
    )) {
      return;
    }
    if (ref.mounted) {
      state = PublishSchedulerState(
        active: true,
        runningJobId: candidate.id,
        lastTickUtc: state.lastTickUtc,
      );
    }
    Timer? watch;
    try {
      var job = _cache.getPublishJob(candidate.id);
      if (job == null || job.revision != candidate.revision) return;
      final draft = _draft(job);
      if (draft == null) {
        _queue.transition(
          job,
          PublishJobState.needsAttention,
          'draftMissing',
          attention: PublishJobAttention.validation,
          message: _tr('The draft was deleted.', 'Черновик удалён.'),
        );
        return;
      }
      final attempt = _cache.getPublishAttempt(job.attemptId);
      final reconcile = attempt != null && attempt.blocksNewDelivery;
      if (job.state == PublishJobState.needsAttention && !reconcile) {
        // Nothing reached the platform: stop automatic checks, keep attention.
        _queue.transition(
          job,
          PublishJobState.needsAttention,
          'nothingToReconcile',
          attention: PublishJobAttention.reconciliation,
          change: (current) => current.copyWith(clearNextRun: true),
        );
        return;
      }
      if (!reconcile) {
        final issue = await _preflight(job, started);
        if (issue != null) {
          final current = _cache.getPublishJob(job.id);
          if (current != null &&
              canTransitionPublishJob(current.state, PublishJobState.needsAttention)) {
            _queue.transition(
              current,
              PublishJobState.needsAttention,
              'preflight',
              attention: issue.attention,
              message: issue.message,
            );
          }
          return;
        }
        job = _cache.getPublishJob(job.id) ?? job;
        if (job.state != PublishJobState.due) return;
      }
      job = _queue.transition(
        job,
        PublishJobState.running,
        reconcile ? 'statusCheck' : 'started',
        change: (current) => current.copyWith(
          // A failed attempt without remote state is never continued.
          attemptId: attempt != null && !reconcile
              ? PublishQueueNotifier.newId()
              : null,
          reconcileChecks: reconcile ? current.reconcileChecks + 1 : null,
          clearNextRun: true,
        ),
      );
      var renewedAt = started;
      final jobId = job.id;
      watch = Timer.periodic(const Duration(seconds: 2), (_) {
        final now = _clock.nowUtc();
        if (now.difference(renewedAt) >= leaseRenewal) {
          renewedAt = now;
          _cache.tryLeasePublishJob(
            jobId,
            instanceId,
            nowUtc: now,
            untilUtc: now.add(lease),
          );
        }
        if (_cache.getPublishJob(jobId)?.state ==
            PublishJobState.cancelRequested) {
          _publisher.stopPublicationTransfer();
        }
      });
      PlatformUploadResult? result;
      final saved = reconcile ? attempt.confirmedMetadata : job.metadataSnapshot;
      var metadata = publishMetadataDraftFor(
        job.destination,
        draft.metadata,
        saved: saved,
      );
      if (job.mode == PublishJobMode.platformScheduled && !reconcile) {
        metadata = metadata.copyWith(
          youtubePrivacy: YouTubePrivacyStatus.privateVideo,
          publishAt: job.schedule.instantUtc,
        );
      }
      final copy = job.localCopy;
      final media = draft.media;
      final delivered = await _publisher.executePublishOperation(
        // Delivery verifies and stages the job's copy exactly like the source.
        draft: copy == null || media == null
            ? draft
            : draft.copyWith(
                filePath: copy.path,
                media: media.withFingerprint(copy.fingerprint),
              ),
        destination: job.destination,
        operation: job.operation,
        attemptId: job.attemptId,
        metadata: metadata,
        isRu: _isRu,
        onUpdate: (_) {},
        tiktok: job.operation == PublishOperation.tiktokDirectPost
            ? _tiktokOptions(job.metadataSnapshot)
            : null,
        instagram: job.destination == PublishDestination.instagramReels
            ? InstagramReelsOptions(
                thumbnailOffsetMs: saved['thumbnailOffsetMs'] as int?,
                isAiGenerated: saved['isAiGenerated'] as bool?,
              )
            : null,
        confirmed: true,
        prior: reconcile ? attempt : null,
        onResult: (value) => result = value,
      );
      _finish(jobId, delivered, result);
    } on Object catch (error) {
      final job = _cache.getPublishJob(candidate.id);
      if (job != null &&
          canTransitionPublishJob(job.state, PublishJobState.needsAttention)) {
        _queue.transition(
          job,
          PublishJobState.needsAttention,
          'schedulerError',
          attention: PublishJobAttention.reconciliation,
          message: '$error',
        );
      }
    } finally {
      watch?.cancel();
      _cache.releasePublishJobLease(candidate.id, instanceId);
      if (ref.mounted) {
        state = PublishSchedulerState(
          active: _lock != null,
          lastTickUtc: state.lastTickUtc,
        );
        _queue.refresh();
      }
      _arm(Duration.zero);
    }
  }

  static TikTokPostOptions? _tiktokOptions(Map<String, Object?> saved) {
    final privacy = saved['tiktokPrivacy'] as String?;
    if (privacy == null) return null;
    return TikTokPostOptions(
      // The client queries the current creator info and compares it with the
      // confirmed account and options before any upload starts.
      creator: TikTokCreatorInfo(
        username: saved['creatorUsername'] as String? ?? '',
        nickname: saved['creatorNickname'] as String? ?? '',
        privacyOptions: [privacy],
        maxDurationSeconds: 0,
        commentDisabled: false,
        duetDisabled: false,
        stitchDisabled: false,
      ),
      privacy: privacy,
      comments: saved['comments'] == true,
      duet: saved['duet'] == true,
      stitch: saved['stitch'] == true,
      ownBrand: saved['ownBrand'] == true,
      brandedContent: saved['brandedContent'] == true,
      consent: saved['consent'] == true,
    );
  }

  void _finish(
    String jobId,
    PublishAttempt? attempt,
    PlatformUploadResult? result,
  ) {
    final job = _cache.getPublishJob(jobId);
    if (job == null) return;
    final now = _clock.nowUtc();
    if (attempt == null) {
      if (_publisher.publicationState.isPublishing &&
          job.state == PublishJobState.running) {
        _queue.transition(job, PublishJobState.due, 'deferred');
      } else {
        _queue.transition(
          job,
          PublishJobState.needsAttention,
          'refused',
          attention: PublishJobAttention.validation,
          message: _tr(
            'The delivery was refused. Review the job and its existing attempts.',
            'Отправка отклонена. Проверьте задание и его попытки.',
          ),
        );
      }
      return;
    }
    final attemptState =
        attempt.state ?? PublishOperationState.reconciliationRequired;
    final status = result?.httpStatusCode;
    final retryAllowed =
        attemptState == PublishOperationState.failed &&
        !attempt.blocksNewDelivery &&
        job.retryCount < job.maxRetries &&
        result != null &&
        (result.canSafeRetry || status == 429 || (status ?? 0) >= 500);
    final outcome = publishJobOutcome(
      attemptState,
      mode: job.mode,
      retryAllowed: retryAllowed,
    );
    var to = outcome.state;
    if (!canTransitionPublishJob(job.state, to)) {
      // Cancellation was requested during a safe failure.
      to = PublishJobState.cancelled;
    }
    DateTime? nextRun;
    if (to == PublishJobState.waitingRetry) {
      var delay = publishRetryDelay(result?.retryAfter, job.retryCount + 1, now: now);
      if (status == 429 &&
          job.destination == PublishDestination.tiktok &&
          delay < tiktokRateLimitWait) {
        delay = tiktokRateLimitWait;
      }
      nextRun = now.add(delay);
    } else if (to == PublishJobState.platformScheduled) {
      nextRun = job.schedule.instantUtc.add(youtubeVerifyDelay);
    } else if (outcome.attention == PublishJobAttention.reconciliation &&
        job.reconcileChecks < maxReconcileChecks &&
        // After a user cancel nothing continues automatically.
        job.state != PublishJobState.cancelRequested) {
      nextRun = now.add(reconcileInterval);
    }
    final error = attempt.history.isEmpty ? null : attempt.history.last.error;
    _queue.transition(
      job,
      to,
      'attempt:${attemptState.name}',
      attention: to == PublishJobState.needsAttention ? outcome.attention : null,
      message: error,
      change: (current) => current.copyWith(
        retryCount: to == PublishJobState.waitingRetry
            ? current.retryCount + 1
            : null,
        nextRunUtc: nextRun,
        clearNextRun: nextRun == null,
        lastError: error,
        clearError: error == null,
      ),
    );
  }

  /// After the scheduled time, confirms with YouTube that the video is public.
  Future<void> _verifyPlatformScheduled(DateTime now) async {
    for (final job in _cache.getPublishJobs()) {
      if (job.state != PublishJobState.platformScheduled ||
          job.runAtUtc.isAfter(now)) {
        continue;
      }
      final videoId = _cache.getPublishAttempt(job.attemptId)?.remoteId;
      final status = videoId == null
          ? null
          : await _publisher.youtubePublicationStatus(job.accountId, videoId);
      final current = _cache.getPublishJob(job.id);
      if (current == null || current.state != PublishJobState.platformScheduled) {
        continue;
      }
      if (status?.remotePrivacyStatus == 'public') {
        _queue.transition(current, PublishJobState.published, 'youtubePublic');
      } else if (status?.httpStatusCode == 401 ||
          status?.httpStatusCode == 403 ||
          videoId == null ||
          now.difference(job.schedule.instantUtc) > youtubeGiveUp) {
        _queue.transition(
          current,
          PublishJobState.needsAttention,
          'youtubeNotPublic',
          attention: status?.httpStatusCode == 401 || status?.httpStatusCode == 403
              ? PublishJobAttention.authorization
              : PublishJobAttention.reconciliation,
          message: _tr(
            'YouTube has not confirmed that the scheduled video is public. Check it in YouTube Studio.',
            'YouTube не подтвердил, что запланированное видео стало публичным. Проверьте его в YouTube Studio.',
          ),
          change: (j) => j.copyWith(clearNextRun: true),
        );
      } else {
        _queue.transition(
          current,
          PublishJobState.platformScheduled,
          'youtubeWaiting',
          change: (j) => j.copyWith(nextRunUtc: now.add(youtubeRecheck)),
        );
      }
    }
  }
}
