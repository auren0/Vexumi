import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_queue.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';

class _Clock implements PublishClock {
  _Clock(this.now);
  DateTime now;
  @override
  DateTime nowUtc() => now;
  @override
  Duration monotonic() => Duration.zero;
}

final _t0 = DateTime.utc(2026, 12, 5, 12);
final _fingerprint = PublishFileFingerprint(600000, 1, 'a' * 64);

PublishSchedule _at(DateTime utc) => PublishSchedule(
  instantUtc: utc,
  timeZoneId: 'Europe/Berlin',
  wallTime: utc.add(const Duration(hours: 1)).toIso8601String().substring(0, 16),
  offsetMinutes: 60,
);

PublishJob _job(
  String id, {
  PublishDestination destination = PublishDestination.youtubeVideo,
  PublishJobState state = PublishJobState.scheduled,
  String sha = 'a',
}) => PublishJob(
  id: id,
  draftId: 'draft-1',
  attemptId: 'attempt-$id',
  destination: destination,
  operation: destination == PublishDestination.tiktok
      ? PublishOperation.tiktokInbox
      : PublishOperation.youtubeVideo,
  accountId: 'channel-1',
  mode: PublishJobMode.localScheduled,
  schedule: _at(_t0.add(const Duration(hours: 2))),
  state: state,
  filePath: r'C:\videos\clip.mp4',
  fingerprint: PublishFileFingerprint(600000, 1, sha * 64),
  metadataSnapshot: const {
    'title': 'Clip',
    'hashtags': ['#a'],
  },
  createdAt: _t0,
  updatedAt: _t0,
);

PublishJobEvent _event(PublishJob job, String reason) => PublishJobEvent(
  jobId: job.id,
  at: _t0,
  to: job.state,
  reason: reason,
);

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vexumi-stage952-');
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  Future<SqliteCacheService> open() async {
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    addTearDown(cache.dispose);
    return cache;
  }

  group('state machine', () {
    test('terminal states are closed and only a failed job may be re-queued', () {
      for (final state in PublishJobState.values.where((s) => s.isTerminal)) {
        final next = PublishJobState.values
            .where((to) => canTransitionPublishJob(state, to))
            .toSet();
        expect(
          next,
          state == PublishJobState.failed
              ? {PublishJobState.scheduled, PublishJobState.due}
              : isEmpty,
          reason: state.name,
        );
      }
    });

    test('a running job is never cancelled directly or paused', () {
      const running = PublishJobState.running;
      expect(canTransitionPublishJob(running, PublishJobState.cancelRequested), isTrue);
      expect(canTransitionPublishJob(running, PublishJobState.paused), isFalse);
      expect(canTransitionPublishJob(running, PublishJobState.scheduled), isFalse);
      expect(
        canTransitionPublishJob(PublishJobState.platformScheduled, PublishJobState.cancelled),
        isFalse,
      );
    });

    test('uncertain attempt states require reconciliation, never a retry', () {
      for (final state in const [
        PublishOperationState.uploading,
        PublishOperationState.processing,
        PublishOperationState.creatingContainer,
        PublishOperationState.readyToPublish,
        PublishOperationState.publishing,
        PublishOperationState.cancellationRequested,
        PublishOperationState.reconciliationRequired,
      ]) {
        final outcome = publishJobOutcome(
          state,
          mode: PublishJobMode.localScheduled,
          retryAllowed: true,
        );
        expect(outcome.state, PublishJobState.needsAttention, reason: state.name);
        expect(outcome.attention, PublishJobAttention.reconciliation);
      }
      expect(
        publishJobOutcome(
          PublishOperationState.failed,
          mode: PublishJobMode.localScheduled,
          retryAllowed: false,
        ).state,
        PublishJobState.failed,
      );
      expect(
        publishJobOutcome(
          PublishOperationState.failed,
          mode: PublishJobMode.localScheduled,
          retryAllowed: true,
        ).state,
        PublishJobState.waitingRetry,
      );
      expect(
        publishJobOutcome(
          PublishOperationState.published,
          mode: PublishJobMode.platformScheduled,
          retryAllowed: false,
        ).state,
        PublishJobState.platformScheduled,
      );
      expect(
        publishJobOutcome(
          PublishOperationState.deliveredToPlatformDraft,
          mode: PublishJobMode.localScheduled,
          retryAllowed: false,
        ).state,
        PublishJobState.deliveredToInbox,
      );
      expect(
        publishJobOutcome(
          PublishOperationState.authorizationRequired,
          mode: PublishJobMode.localScheduled,
          retryAllowed: true,
        ).attention,
        PublishJobAttention.authorization,
      );
    });

    test('only YouTube offers a platform-side schedule', () {
      expect(
        publishJobModesFor(PublishDestination.youtubeShorts),
        contains(PublishJobMode.platformScheduled),
      );
      for (final d in const [
        PublishDestination.tiktok,
        PublishDestination.instagramReels,
      ]) {
        expect(publishJobModesFor(d), isNot(contains(PublishJobMode.platformScheduled)));
      }
      expect(publishJobModesFor(PublishDestination.localFile), isEmpty);
      expect(
        publishDedupeKey(PublishDestination.youtubeVideo, 'c', 'x'),
        publishDedupeKey(PublishDestination.youtubeShorts, 'c', 'x'),
      );
    });

    test('job JSON round-trips with schedule, policy and fingerprint', () {
      final job = _job('json').copyWith(
        missedPolicy: const MissedPolicy.runIfWithin(Duration(minutes: 45)),
        nextRunUtc: _t0.add(const Duration(minutes: 5)),
        attention: PublishJobAttention.missed,
        consentAt: _t0,
        lastError: 'late',
      );
      final copy = PublishJob.fromJson(
        jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>,
        revision: 4,
      );
      expect(copy.toJson(), job.toJson());
      expect(copy.revision, 4);
      expect(copy.schedule, job.schedule);
      expect(copy.missedPolicy, job.missedPolicy);
      expect(copy.runAtUtc, _t0.add(const Duration(minutes: 5)));
      expect(
        () => PublishJob.fromJson({...job.toJson(), 'schemaVersion': 2}),
        throwsFormatException,
      );
    });
  });

  group('SQLite', () {
    test('migrates an unversioned Publish Studio database once and keeps its data', () async {
      final root = Directory(p.join(directory.path, 'vexumi_data'))..createSync();
      final legacy = sqlite3.open(p.join(root.path, 'vexumi_cache.db'));
      final attempt = PublishAttempt(
        id: 'legacy-attempt',
        draftId: 'legacy-draft',
        destination: PublishDestination.youtubeVideo,
        startedAt: _t0,
        outcome: PublishAttemptOutcome.succeeded,
        accountId: 'channel-1',
        fingerprint: _fingerprint,
        remoteId: 'video-1',
        state: PublishOperationState.published,
      );
      legacy.execute('''
        CREATE TABLE publish_attempts (id TEXT PRIMARY KEY, draft_id TEXT NOT NULL,
          updated_at TEXT NOT NULL, document TEXT NOT NULL);
      ''');
      legacy.execute('INSERT INTO publish_attempts VALUES (?, ?, ?, ?)', [
        attempt.id,
        attempt.draftId,
        _t0.toIso8601String(),
        jsonEncode(attempt.toJson()),
      ]);
      expect(legacy.select('PRAGMA user_version').first.columnAt(0), 0);
      legacy.close();

      final cache = await open();
      expect(cache.publishQueueReadOnly, isFalse);
      expect(cache.getPublishAttempt('legacy-attempt')?.remoteId, 'video-1');
      expect(cache.getPublishJobs(), isEmpty);
      cache.savePublishJob(_job('one'), expectedRevision: 0);
      cache.dispose();

      final reopened = await open();
      expect(reopened.getPublishJobs().single.id, 'one');
      final check = sqlite3.open(p.join(root.path, 'vexumi_cache.db'));
      addTearDown(check.close);
      expect(
        check.select('PRAGMA user_version').first.columnAt(0),
        SqliteCacheService.publishSchemaVersion,
      );
    });

    test('a database from a newer build keeps the queue read-only', () async {
      final cache = await open();
      cache.savePublishJob(_job('kept'), expectedRevision: 0);
      cache.dispose();
      final db = sqlite3.open(p.join(directory.path, 'vexumi_data', 'vexumi_cache.db'));
      db.execute('PRAGMA user_version = 99;');
      db.close();

      final newer = await open();
      expect(newer.publishQueueReadOnly, isTrue);
      expect(newer.getPublishJobs().single.id, 'kept');
      expect(
        () => newer.savePublishJob(_job('new'), expectedRevision: 0),
        throwsA(isA<PublishQueueReadOnly>()),
      );
      final now = _t0;
      expect(
        newer.tryLeasePublishJob('kept', 'a', nowUtc: now, untilUtc: now),
        isFalse,
      );
    });

    test('revisions reject stale writes and roll back the history event', () async {
      final cache = await open();
      final stored = cache.savePublishJob(
        _job('cas'),
        expectedRevision: 0,
        event: _event(_job('cas'), 'created'),
      );
      expect(stored.revision, 1);
      final paused = cache.savePublishJob(
        stored.copyWith(state: PublishJobState.paused),
        expectedRevision: 1,
        event: _event(stored, 'paused'),
      );
      expect(paused.revision, 2);
      expect(
        () => cache.savePublishJob(
          stored.copyWith(state: PublishJobState.cancelled),
          expectedRevision: 1,
          event: _event(stored, 'stale'),
        ),
        throwsA(isA<PublishJobConflict>()),
      );
      expect(
        () => cache.savePublishJob(_job('cas'), expectedRevision: 0),
        throwsA(isA<PublishJobConflict>()),
      );
      expect(cache.getPublishJob('cas')?.state, PublishJobState.paused);
      expect(cache.getPublishJob('cas')?.revision, 2);
      expect(
        cache.getPublishJobEvents('cas').map((e) => e.reason),
        ['created', 'paused'],
      );
    });

    test('one active job per video, account and platform group', () async {
      final cache = await open();
      final first = cache.savePublishJob(_job('first'), expectedRevision: 0);
      expect(
        () => cache.savePublishJob(
          _job('shorts', destination: PublishDestination.youtubeShorts),
          expectedRevision: 0,
        ),
        throwsA(isA<PublishJobDuplicate>()),
      );
      cache.savePublishJob(
        _job('tiktok', destination: PublishDestination.tiktok),
        expectedRevision: 0,
      );
      cache.savePublishJob(_job('other', sha: 'b'), expectedRevision: 0);
      expect(cache.getPublishJobEvents('shorts'), isEmpty);

      // Released states free the reservation; finished deliveries keep it.
      cache.savePublishJob(
        first.copyWith(state: PublishJobState.published),
        expectedRevision: 1,
      );
      expect(
        () => cache.savePublishJob(_job('again'), expectedRevision: 0),
        throwsA(isA<PublishJobDuplicate>()),
      );
      for (final released in const [
        PublishJobState.failed,
        PublishJobState.cancelled,
        PublishJobState.skipped,
      ]) {
        final job = cache.getPublishJobs().firstWhere(
          (j) => j.dedupeKey == first.dedupeKey && !j.state.releasesDedupe,
        );
        cache.savePublishJob(
          job.copyWith(state: released),
          expectedRevision: job.revision,
        );
        cache.savePublishJob(_job('after-${released.name}'), expectedRevision: 0);
      }
      expect(cache.hasActivePublishJobs('draft-1'), isTrue);
    });

    test('leases exclude a second connection until they expire', () async {
      final a = await open();
      a.savePublishJob(_job('lease'), expectedRevision: 0);
      final b = SqliteCacheService();
      await b.init(overrideDirectory: directory.path);
      addTearDown(b.dispose);
      final until = _t0.add(const Duration(minutes: 2));

      expect(a.tryLeasePublishJob('lease', 'A', nowUtc: _t0, untilUtc: until), isTrue);
      expect(
        b.tryLeasePublishJob('lease', 'B', nowUtc: _t0.add(const Duration(minutes: 1)), untilUtc: until),
        isFalse,
      );
      b.releasePublishJobLease('lease', 'B');
      expect(a.publishJobLease('lease').owner, 'A');
      expect(
        a.tryLeasePublishJob('lease', 'A', nowUtc: _t0, untilUtc: until.add(const Duration(minutes: 1))),
        isTrue,
      );
      expect(
        b.tryLeasePublishJob('lease', 'B', nowUtc: until.add(const Duration(minutes: 1)), untilUtc: until.add(const Duration(minutes: 5))),
        isTrue,
      );
      expect(a.publishJobLease('lease').owner, 'B');
      b.releasePublishJobLease('lease', 'B');
      expect(a.publishJobLease('lease').owner, isNull);
      expect(b.tryLeasePublishJob('missing', 'B', nowUtc: _t0, untilUtc: until), isFalse);
    });
  });

  group('queue', () {
    late SqliteCacheService cache;
    late ProviderContainer container;
    late _Clock clock;
    late File video;
    late PublishDraft draft;

    // YouTube scheduled publishing always ends public.
    const metadata = PublishMetadataDraft(
      title: 'Clip',
      description: 'Queued',
      hashtags: ['#fixture'],
      madeForKids: false,
      containsSyntheticMedia: false,
      youtubePrivacy: YouTubePrivacyStatus.publicVideo,
    );

    setUp(() async {
      video = File(p.join(directory.path, 'fixture.mp4'));
      final handle = await video.open(mode: FileMode.write);
      await handle.truncate(600000);
      await handle.close();
      cache = await open();
      final vault = SecureCredentialsService();
      await vault.init(overrideDirectory: cache.cacheRootPath);
      vault.setSecret('youtube.access_token', 'isolated-youtube-token');
      vault.setSecret('youtube.channel_id', 'channel-1');
      vault.setSecret(
        'youtube.scopes',
        'https://www.googleapis.com/auth/youtube.upload',
      );
      clock = _Clock(DateTime.now().toUtc());
      container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          secureCredentialsProvider.overrideWithValue(vault),
          publishClockProvider.overrideWithValue(clock),
        ],
      );
      addTearDown(container.dispose);
      container.read(platformIntegrationsProvider.notifier);
      await Future<void>.delayed(Duration.zero);
      final fingerprint = await PublishFileFingerprint.read(video.path);
      draft = PublishDraft(
        id: 'draft-1',
        name: 'Queued draft',
        sourceProjectId: 'project',
        filePath: video.path,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        destinations: const {PublishDestination.youtubeVideo},
        metadata: const PublishMetadata(
          common: {
            PublishField.title: 'Clip',
            PublishField.description: 'Queued',
            PublishField.visibility: 'privateVideo',
          },
        ),
        preparation: PublishPreparation.verified,
        media: VerifiedPublishMedia(
          fingerprint: fingerprint,
          container: 'mp4',
          width: 1920,
          height: 1080,
          hasVideo: true,
          hasAudio: false,
          videoCodec: 'h264',
          fpsNum: 30,
          fpsDen: 1,
          videoDurationUs: 5000000,
        ),
      );
    });

    PublishQueueNotifier queue() => container.read(publishQueueProvider.notifier);

    Future<PublishJobResult> enqueue({
      PublishJobMode mode = PublishJobMode.platformScheduled,
      PublishDestination destination = PublishDestination.youtubeVideo,
      PublishOperation operation = PublishOperation.youtubeVideo,
      PublishMetadataDraft data = metadata,
      Duration ahead = const Duration(hours: 3),
    }) => queue().enqueue(
      draft: draft,
      destination: destination,
      operation: operation,
      mode: mode,
      schedule: _at(clock.now.add(ahead)),
      metadata: data,
      isRu: false,
    );

    test('YouTube scheduled publishing requires public visibility', () async {
      final private = await enqueue(
        data: metadata.copyWith(youtubePrivacy: YouTubePrivacyStatus.privateVideo),
      );
      expect(private.job, isNull);
      expect(private.issues.single, contains('makes the video public'));
      final local = await enqueue(
        mode: PublishJobMode.localScheduled,
        data: metadata.copyWith(youtubePrivacy: YouTubePrivacyStatus.unlisted),
      );
      expect(local.issues, isEmpty);
      expect(local.job!.metadataSnapshot['privacy'], 'unlisted');
    });

    test('enqueue validates, snapshots and survives a restart', () async {
      final result = await enqueue();
      expect(result.issues, isEmpty);
      final job = result.job!;
      expect(job.state, PublishJobState.scheduled);
      expect(job.accountId, 'channel-1');
      expect(job.fingerprint.sha256Hex, draft.media!.fingerprint.sha256Hex);
      expect(job.metadataSnapshot['madeForKids'], false);
      expect(job.metadataSnapshot['title'], 'Clip');
      expect(
        publishMetadataDraftFor(
          job.destination,
          draft.metadata,
          saved: job.metadataSnapshot,
        ).description,
        'Queued',
      );
      expect(cache.getPublishDrafts().single.id, draft.id);
      expect(container.read(publishQueueProvider).jobs.single.id, job.id);

      final duplicate = await enqueue(mode: PublishJobMode.localScheduled);
      expect(duplicate.job, isNull);
      expect(duplicate.issues.single, contains('already queued'));

      final reopened = SqliteCacheService();
      await reopened.init(overrideDirectory: directory.path);
      addTearDown(reopened.dispose);
      expect(reopened.getPublishJob(job.id)?.toJson(), job.toJson());
      expect(reopened.getPublishJobEvents(job.id).single.reason, 'created');
    });

    test('enqueue refuses unsupported modes, past times, missing declarations and changed files', () async {
      expect(
        (await enqueue(
          destination: PublishDestination.tiktok,
          operation: PublishOperation.tiktokInbox,
        )).issues,
        isNotEmpty,
      );
      expect((await enqueue(ahead: const Duration(seconds: 30))).issues, isNotEmpty);
      final undeclared = await enqueue(
        data: const PublishMetadataDraft(
          title: 'Clip',
          description: 'Queued',
          hashtags: [],
        ),
      );
      expect(undeclared.issues.join(), contains('declarations'));
      await video.writeAsBytes([1, 2, 3], mode: FileMode.append);
      expect((await enqueue()).issues.join(), contains('changed or is missing'));
      expect(cache.getPublishJobs(), isEmpty);
    });

    test('an attempt that reached the platform blocks a new job', () async {
      cache.savePublishAttempt(
        PublishAttempt(
          id: 'sent',
          draftId: draft.id,
          destination: PublishDestination.youtubeShorts,
          startedAt: clock.now,
          outcome: PublishAttemptOutcome.uploading,
          accountId: 'channel-1',
          fingerprint: draft.media!.fingerprint,
          confirmedBytes: 262144,
          state: PublishOperationState.reconciliationRequired,
        ),
      );
      final result = await enqueue();
      expect(result.job, isNull);
      expect(result.issues.join(), contains('already delivered'));
    });

    test('pause, resume, reschedule, queue pause and cancel are persisted with history', () async {
      final id = (await enqueue()).job!.id;
      final q = queue();
      expect(q.pauseJob(id).state, PublishJobState.paused);
      final later = _at(clock.now.add(const Duration(days: 1)));
      final moved = q.reschedule(id, later, isRu: false);
      expect(moved.job?.state, PublishJobState.paused);
      expect(moved.job?.schedule, later);
      expect(
        q.reschedule(id, _at(clock.now), isRu: false).issues,
        isNotEmpty,
      );
      expect(q.resumeJob(id).state, PublishJobState.scheduled);
      expect(() => q.resumeJob(id), throwsStateError);

      q.pauseQueue();
      expect(container.read(publishQueueProvider).paused, isTrue);
      expect(cache.getSetting(PublishQueueNotifier.pausedSettingKey), 'true');
      q.resumeQueue();
      expect(container.read(publishQueueProvider).paused, isFalse);

      expect(q.cancelJob(id).state, PublishJobState.cancelled);
      expect(() => q.pauseJob(id), throwsStateError);
      expect(
        q.history(id).map((e) => e.reason),
        ['created', 'paused', 'rescheduled', 'resumed', 'cancelled'],
      );
      expect(cache.hasActivePublishJobs(draft.id), isFalse);
      // The cancelled job released the reservation for a new one.
      expect((await enqueue()).issues, isEmpty);
    });

    test('a running job only requests cancellation', () async {
      final job = (await enqueue()).job!;
      final due = cache.savePublishJob(
        job.copyWith(state: PublishJobState.due),
        expectedRevision: job.revision,
      );
      final running = cache.savePublishJob(
        due.copyWith(state: PublishJobState.running),
        expectedRevision: due.revision,
      );
      expect(queue().cancelJob(running.id).state, PublishJobState.cancelRequested);
      expect(
        queue().reschedule(running.id, _at(clock.now.add(const Duration(days: 2))), isRu: false).issues,
        isNotEmpty,
      );
    });

    test('retry is offered only when the attempt created no remote state', () async {
      final job = (await enqueue(mode: PublishJobMode.localScheduled)).job!;
      cache.savePublishAttempt(
        PublishAttempt(
          id: job.attemptId,
          draftId: draft.id,
          destination: job.destination,
          startedAt: clock.now,
          outcome: PublishAttemptOutcome.uploading,
          accountId: job.accountId,
          fingerprint: job.fingerprint,
          remoteSessionCreated: true,
          state: PublishOperationState.reconciliationRequired,
        ),
      );
      final due = cache.savePublishJob(
        job.copyWith(state: PublishJobState.due),
        expectedRevision: job.revision,
      );
      final attention = cache.savePublishJob(
        due.copyWith(
          state: PublishJobState.needsAttention,
          attention: PublishJobAttention.reconciliation,
        ),
        expectedRevision: due.revision,
      );
      expect(queue().retryNow(attention.id, isRu: false).job, isNull);
      expect(
        queue().reschedule(attention.id, _at(clock.now.add(const Duration(days: 1))), isRu: false).job,
        isNull,
      );

      // A failed attempt without remote state may be retried with a new id.
      cache.savePublishAttempt(
        PublishAttempt(
          id: job.attemptId,
          draftId: draft.id,
          destination: job.destination,
          startedAt: clock.now,
          outcome: PublishAttemptOutcome.failed,
          accountId: job.accountId,
          fingerprint: job.fingerprint,
          state: PublishOperationState.failed,
        ),
      );
      final failed = cache.savePublishJob(
        attention.copyWith(state: PublishJobState.failed),
        expectedRevision: attention.revision,
      );
      final retried = queue().retryNow(failed.id, isRu: false);
      expect(retried.issues, isEmpty);
      expect(retried.job?.state, PublishJobState.due);
      expect(retried.job?.attemptId, isNot(job.attemptId));
      expect(retried.job?.nextRunUtc, clock.now);
    });
  });

  test('a stored attempt id is not reused for a new delivery', () async {
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    addTearDown(cache.dispose);
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: cache.cacheRootPath);
    vault.setSecret('youtube.access_token', 'isolated-youtube-token');
    vault.setSecret('youtube.channel_id', 'channel-1');
    vault.setSecret('youtube.scopes', 'https://www.googleapis.com/auth/youtube.upload');
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        secureCredentialsProvider.overrideWithValue(vault),
      ],
    );
    addTearDown(container.dispose);
    final publisher = container.read(platformIntegrationsProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    final video = File(p.join(directory.path, 'reuse.mp4'))
      ..writeAsBytesSync(List.filled(1024, 7));
    final fingerprint = await PublishFileFingerprint.read(video.path);
    final draft = PublishDraft(
      id: 'draft-reuse',
      name: 'Reuse',
      sourceProjectId: 'project',
      filePath: video.path,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      preparation: PublishPreparation.verified,
      media: VerifiedPublishMedia(
        fingerprint: fingerprint,
        container: 'mp4',
        width: 1920,
        height: 1080,
        hasVideo: true,
        hasAudio: false,
        videoCodec: 'h264',
        fpsNum: 30,
        fpsDen: 1,
        videoDurationUs: 5000000,
      ),
    );
    // A failed attempt of another draft whose id a caller tries to reuse.
    cache.savePublishAttempt(
      PublishAttempt(
        id: 'taken',
        draftId: 'another-draft',
        destination: PublishDestination.youtubeVideo,
        startedAt: _t0,
        outcome: PublishAttemptOutcome.failed,
        state: PublishOperationState.failed,
      ),
    );
    final result = await publisher.executePublishOperation(
      draft: draft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      attemptId: 'taken',
      metadata: _reuseMetadata,
      isRu: false,
      onUpdate: (_) {},
    );
    expect(result, isNull);
    expect(cache.getPublishAttempt('taken')?.draftId, 'another-draft');
  });
}

const _reuseMetadata = PublishMetadataDraft(
  title: 'Clip',
  description: 'Queued',
  hashtags: [],
  madeForKids: false,
  containsSyntheticMedia: false,
);
