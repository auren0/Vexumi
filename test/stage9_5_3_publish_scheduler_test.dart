import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_queue.dart';
import 'package:vexumi/integrations/publish_scheduler.dart';
import 'package:vexumi/integrations/publish_time_zones.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';

class _Clock implements PublishClock {
  _Clock(this.now);
  DateTime now;
  Duration elapsed = Duration.zero;

  /// Real time passing: wall and monotonic clocks move together.
  void pass(Duration duration) {
    now = now.add(duration);
    elapsed += duration;
  }

  @override
  DateTime nowUtc() => now;
  @override
  Duration monotonic() => elapsed;
}

const _metadata = PublishMetadataDraft(
  title: 'Scheduled clip',
  description: 'Queued',
  hashtags: ['#fixture'],
  madeForKids: false,
  containsSyntheticMedia: false,
);

/// Loopback stand-in for the YouTube resumable upload and status endpoints.
class _YouTube {
  _YouTube(this.server, this.size);
  final HttpServer server;
  final int size;
  int sessions = 0;
  int statusReads = 0;
  int committed = 0;
  final metadata = <Map<String, dynamic>>[];
  final initFailures = <({int code, String? retryAfter})>[];
  String privacy = 'private';
  Completer<void>? holdChunks;

  String get base => 'http://127.0.0.1:${server.port}';

  void listen() => server.listen((request) async {
    try {
      await _handle(request);
    } on Object {
      // A cancelled client may already have closed the connection.
    }
  });

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    switch (request.uri.path) {
      case '/youtube/upload':
        final body = await utf8.decoder.bind(request).join();
        if (initFailures.isNotEmpty) {
          final failure = initFailures.removeAt(0);
          response.statusCode = failure.code;
          if (failure.retryAfter != null) {
            response.headers.set('retry-after', failure.retryAfter!);
          }
          break;
        }
        sessions++;
        metadata.add(jsonDecode(body) as Map<String, dynamic>);
        response.headers.set('location', '$base/session?upload_id=$sessions');
      case '/session':
        await request.drain<void>();
        final hold = holdChunks;
        if (hold != null) await hold.future;
        final range = request.headers.value('content-range')!;
        if (range.startsWith('bytes */')) {
          response.statusCode = 308;
          if (committed > 0) {
            response.headers.set('range', 'bytes=0-${committed - 1}');
          }
          break;
        }
        final end = int.parse(RegExp(r'-(\d+)/').firstMatch(range)!.group(1)!);
        committed = end + 1;
        if (committed < size) {
          response.statusCode = 308;
          response.headers.set('range', 'bytes=0-$end');
        } else {
          response.write(jsonEncode({'id': 'video-$sessions'}));
        }
      case '/youtube/videos':
        await request.drain<void>();
        statusReads++;
        final id = request.uri.queryParameters['id'];
        response.write(
          jsonEncode({
            'items': [
              {
                'id': id,
                'status': {
                  'uploadStatus': 'processed',
                  'privacyStatus': privacy,
                  if (metadata.isNotEmpty)
                    'publishAt': ?(metadata.last['status'] as Map)['publishAt'],
                },
              },
            ],
          }),
        );
      default:
        await request.drain<void>();
        response.statusCode = 404;
    }
    await response.close();
  }
}

void main() {
  late Directory directory;
  late HttpServer server;
  late _YouTube youtube;
  late File video;
  late _Clock clock;
  late PublishDraft draft;
  late List<ProviderContainer> containers;
  late List<SqliteCacheService> caches;
  int? freeSpace;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vexumi-stage953-');
    video = File(p.join(directory.path, 'fixture.mp4'));
    final handle = await video.open(mode: FileMode.write);
    await handle.truncate(600000);
    await handle.close();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    youtube = _YouTube(server, 600000)..listen();
    clock = _Clock(DateTime.now().toUtc());
    containers = [];
    caches = [];
    freeSpace = null;
    final fingerprint = await PublishFileFingerprint.read(video.path);
    draft = PublishDraft(
      id: 'draft-1',
      name: 'Scheduled draft',
      sourceProjectId: 'project',
      filePath: video.path,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      destinations: const {PublishDestination.youtubeVideo},
      metadata: const PublishMetadata(
        common: {
          PublishField.title: 'Scheduled clip',
          PublishField.description: 'Queued',
          PublishField.visibility: 'publicVideo',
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

  tearDown(() async {
    for (final container in containers.reversed) {
      container.dispose();
    }
    for (final cache in caches) {
      cache.dispose();
    }
    await server.close(force: true);
    await directory.delete(recursive: true);
  });

  /// One running Vexumi process over the shared data directory. A cold
  /// process has not shown any screen that reads the accounts yet.
  Future<ProviderContainer> app({bool cold = false}) async {
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    caches.add(cache);
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: cache.cacheRootPath);
    vault.setSecret('youtube.access_token', 'isolated-youtube-token');
    vault.setSecret('youtube.channel_id', 'channel-1');
    vault.setSecret(
      'youtube.scopes',
      'https://www.googleapis.com/auth/youtube.upload',
    );
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        secureCredentialsProvider.overrideWithValue(vault),
        platformEndpointsProvider.overrideWithValue(
          PlatformEndpointsConfig(
            youtubeResumableUploadUrl: '${youtube.base}/youtube/upload',
            youtubeApiBaseUrl: '${youtube.base}/youtube',
          ),
        ),
        publishClockProvider.overrideWithValue(clock),
        publishSchedulerAutoTickProvider.overrideWithValue(false),
        publishFreeSpaceProvider.overrideWithValue((_) => freeSpace),
      ],
    );
    containers.add(container);
    if (cold) return container;
    container.read(platformIntegrationsProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    return container;
  }

  PublishSchedule at(DateTime utc) => PublishSchedule(
    instantUtc: utc,
    timeZoneId: 'Etc/UTC',
    wallTime: publishWallTimeText(utc),
    offsetMinutes: 0,
  );

  Future<PublishJob> enqueue(
    ProviderContainer container, {
    PublishJobMode mode = PublishJobMode.localScheduled,
    Duration ahead = const Duration(hours: 3),
    MissedPolicy missed = const MissedPolicy.ask(),
    bool copy = false,
  }) async {
    final result = await container
        .read(publishQueueProvider.notifier)
        .enqueue(
          draft: draft,
          destination: PublishDestination.youtubeVideo,
          operation: PublishOperation.youtubeVideo,
          mode: mode,
          schedule: at(clock.now.add(ahead)),
          // The Publish Studio confirmation builds the same metadata.
          metadata: publishMetadataDraftFor(
            PublishDestination.youtubeVideo,
            draft.metadata,
            kids: false,
            synthetic: false,
          ),
          missedPolicy: missed,
          keepLocalCopy: copy,
          isRu: false,
        );
    expect(result.issues, isEmpty);
    return result.job!;
  }

  Future<PublishJob> tick(ProviderContainer container, String jobId) async {
    final scheduler = container.read(publishSchedulerProvider.notifier);
    await scheduler.tick();
    await scheduler.idle();
    return container.read(sqliteCacheProvider).getPublishJob(jobId)!;
  }

  List<String> reasons(ProviderContainer container, String jobId) => container
      .read(sqliteCacheProvider)
      .getPublishJobEvents(jobId)
      .map((event) => event.reason)
      .toList();

  test('a local job waits for its time, publishes once and is never re-sent', () async {
    final container = await app();
    final job = await enqueue(container);
    final scheduler = container.read(publishSchedulerProvider.notifier);
    expect(scheduler.start(), isTrue);

    expect((await tick(container, job.id)).state, PublishJobState.scheduled);
    expect(youtube.sessions, 0);

    clock.pass(const Duration(hours: 3));
    final done = await tick(container, job.id);
    expect(done.state, PublishJobState.published);
    expect(youtube.sessions, 1);
    expect(youtube.metadata.single['status']['privacyStatus'], 'public');
    final attempt = container.read(sqliteCacheProvider).getPublishAttempt(done.attemptId)!;
    expect(attempt.state, PublishOperationState.published);
    expect(attempt.remoteId, 'video-1');

    clock.pass(const Duration(hours: 1));
    await tick(container, job.id);
    expect(youtube.sessions, 1);
    expect(reasons(container, job.id), [
      'created',
      'due',
      'started',
      'attempt:published',
    ]);
  });

  test('a kept MP4 copy is sent after the export is replaced and removed afterwards', () async {
    final container = await app();
    final job = await enqueue(container, copy: true);
    final copy = job.localCopy!;
    final root = container.read(sqliteCacheProvider).cacheRootPath!;
    expect(p.isWithin(p.join(root, 'publish-copies'), copy.path), isTrue);
    expect(copy.fingerprint.sha256Hex, job.fingerprint.sha256Hex);
    expect(copy.fingerprint.size, 600000);
    expect(
      container.read(sqliteCacheProvider).getPublishJob(job.id)!.localCopy!.path,
      copy.path,
    );

    // Another render overwrites the exported file before the publish time.
    await video.writeAsBytes(List.filled(600000, 7), flush: true);
    container.read(publishSchedulerProvider.notifier).start();
    clock.pass(const Duration(hours: 3));
    final done = await tick(container, job.id);
    expect(done.state, PublishJobState.published);
    expect(youtube.sessions, 1);
    expect(youtube.committed, 600000);
    expect(done.localCopy, isNull);
    expect(File(copy.path).existsSync(), isFalse);
  });

  test('an MP4 copy needs free space; cancelled and orphaned copies are removed', () async {
    final container = await app();
    final queue = container.read(publishQueueProvider.notifier);
    freeSpace = 1000;
    final refused = await queue.enqueue(
      draft: draft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      mode: PublishJobMode.localScheduled,
      schedule: at(clock.now.add(const Duration(hours: 3))),
      metadata: publishMetadataDraftFor(
        PublishDestination.youtubeVideo,
        draft.metadata,
        kids: false,
        synthetic: false,
      ),
      keepLocalCopy: true,
      isRu: false,
    );
    expect(refused.job, isNull);
    expect(refused.issues.single, contains('MP4 copy'));
    expect(container.read(publishQueueProvider).jobs, isEmpty);

    freeSpace = null;
    final cancelled = await enqueue(container, copy: true);
    final cancelledCopy = cancelled.localCopy!.path;
    final stopped = queue.cancelJob(cancelled.id);
    expect(stopped.localCopy, isNull);
    expect(File(cancelledCopy).existsSync(), isFalse);

    final kept = await enqueue(container, copy: true);
    final orphan = File(p.join(queue.localCopyDirectory!, 'orphan.mp4'));
    await orphan.writeAsBytes([1, 2, 3]);
    container.read(publishSchedulerProvider.notifier).start();
    expect(orphan.existsSync(), isFalse);
    expect(File(kept.localCopy!.path).existsSync(), isTrue);
  });

  test('only one running Vexumi owns the scheduler', () async {
    final first = await app();
    final second = await app();
    final a = first.read(publishSchedulerProvider.notifier);
    final b = second.read(publishSchedulerProvider.notifier);
    expect(a.start(), isTrue);
    expect(b.start(), isFalse);
    expect(second.read(publishSchedulerProvider).readOnly, isTrue);
    a.halt();
    expect(b.start(), isTrue);
    expect(second.read(publishSchedulerProvider).active, isTrue);
  });

  test('after a start the scheduler waits for saved accounts before a status check', () async {
    final before = await app();
    final job = await enqueue(before, mode: PublishJobMode.platformScheduled);
    final first = before.read(publishSchedulerProvider.notifier);
    expect(first.start(), isTrue);
    expect((await tick(before, job.id)).state, PublishJobState.platformScheduled);
    first.halt();

    // Restart after publishAt: the scheduler is the first reader of the
    // integrations provider and must not see a disconnected account.
    final after = await app(cold: true);
    expect(after.read(publishSchedulerProvider.notifier).start(), isTrue);
    clock.pass(const Duration(hours: 3, minutes: 3));
    youtube.privacy = 'public';
    final reads = youtube.statusReads;
    final published = await tick(after, job.id);
    expect(youtube.statusReads, reads + 1);
    expect(published.state, PublishJobState.published);
    expect(youtube.sessions, 1);
  });

  test('a time missed while closed asks the user unless the policy allows it', () async {
    final container = await app();
    final ask = await enqueue(container);
    clock.pass(const Duration(hours: 5));
    container.read(publishSchedulerProvider.notifier).start();
    final missed = await tick(container, ask.id);
    expect(missed.state, PublishJobState.needsAttention);
    expect(missed.attention, PublishJobAttention.missed);
    expect(youtube.sessions, 0);

    // The user decides to publish now.
    expect(
      container.read(publishQueueProvider.notifier).retryNow(ask.id, isRu: false).issues,
      isEmpty,
    );
    expect((await tick(container, ask.id)).state, PublishJobState.published);
    expect(youtube.sessions, 1);
  });

  test('missed policies skip or run within their window', () async {
    final container = await app();
    final job = await enqueue(
      container,
      missed: const MissedPolicy.runIfWithin(Duration(hours: 3)),
    );
    clock.pass(const Duration(hours: 4));
    container.read(publishSchedulerProvider.notifier).start();
    expect((await tick(container, job.id)).state, PublishJobState.published);
    expect(reasons(container, job.id), contains('missedWithinWindow'));

    final queue = container.read(publishQueueProvider.notifier);
    final other = draft.copyWith(id: 'draft-2');
    // Same file, same account: the published job keeps the reservation.
    final duplicate = await queue.enqueue(
      draft: other,
      destination: PublishDestination.youtubeShorts,
      operation: PublishOperation.youtubeVideo,
      mode: PublishJobMode.localScheduled,
      schedule: at(clock.now.add(const Duration(hours: 1))),
      metadata: _metadata,
      isRu: false,
    );
    expect(duplicate.job, isNull);
  });

  test('a skip policy skips a missed job without contacting the platform', () async {
    final container = await app();
    final job = await enqueue(container, missed: const MissedPolicy.skip());
    clock.pass(const Duration(hours: 4));
    container.read(publishSchedulerProvider.notifier).start();
    expect((await tick(container, job.id)).state, PublishJobState.skipped);
    expect(youtube.sessions + youtube.statusReads, 0);
  });

  test('a clock moved forward holds the job, sleep falls back to the missed policy', () async {
    final container = await app();
    final job = await enqueue(container);
    final scheduler = container.read(publishSchedulerProvider.notifier)..start();
    await tick(container, job.id);

    // The wall clock jumps three hours while only a minute really passed.
    clock.now = clock.now.add(const Duration(hours: 3));
    clock.elapsed += const Duration(minutes: 1);
    final held = await tick(container, job.id);
    expect(held.attention, PublishJobAttention.clockChanged);
    expect(youtube.sessions, 0);

    // After sleep the same gap is reported by Windows and is not a clock change.
    final queue = container.read(publishQueueProvider.notifier);
    queue.reschedule(job.id, at(clock.now.add(const Duration(hours: 1))), isRu: false);
    clock.now = clock.now.add(const Duration(hours: 2));
    scheduler.onSystemEvent('resume');
    final asleep = await tick(container, job.id);
    expect(asleep.attention, PublishJobAttention.missed);
    expect(youtube.sessions, 0);
  });

  test('Retry-After delays a safe retry, which uses a new attempt', () async {
    final container = await app();
    final job = await enqueue(container);
    final scheduler = container.read(publishSchedulerProvider.notifier)..start();
    youtube.initFailures.add((code: 429, retryAfter: '120'));
    clock.pass(const Duration(hours: 3));
    final waiting = await tick(container, job.id);
    expect(waiting.state, PublishJobState.waitingRetry);
    expect(waiting.retryCount, 1);
    expect(waiting.nextRunUtc, clock.now.add(const Duration(seconds: 120)));
    final failed = container.read(sqliteCacheProvider).getPublishAttempt(job.attemptId)!;
    expect(failed.state, PublishOperationState.failed);
    expect(failed.blocksNewDelivery, isFalse);

    clock.pass(const Duration(seconds: 60));
    expect((await tick(container, job.id)).state, PublishJobState.waitingRetry);
    clock.pass(const Duration(seconds: 61));
    final done = await tick(container, job.id);
    expect(scheduler.state.active, isTrue);
    expect(done.state, PublishJobState.published);
    expect(done.attemptId, isNot(job.attemptId));
    expect(youtube.sessions, 1);
    expect(
      container.read(sqliteCacheProvider).getPublishAttempt(job.attemptId)!.state,
      PublishOperationState.failed,
    );
  });

  test('after a crash an operation that reached YouTube is only status-checked', () async {
    final crashed = await app();
    final job = await enqueue(crashed);
    final cache = crashed.read(sqliteCacheProvider);
    var stored = cache.getPublishJob(job.id)!;
    stored = cache.savePublishJob(
      stored.copyWith(state: PublishJobState.due),
      expectedRevision: stored.revision,
    );
    stored = cache.savePublishJob(
      stored.copyWith(state: PublishJobState.running),
      expectedRevision: stored.revision,
    );
    expect(
      cache.tryLeasePublishJob(
        job.id,
        'dead-process',
        nowUtc: clock.now,
        untilUtc: clock.now.add(const Duration(hours: 1)),
      ),
      isTrue,
    );
    cache.savePublishAttempt(
      PublishAttempt(
        id: job.attemptId,
        draftId: draft.id,
        destination: PublishDestination.youtubeVideo,
        startedAt: clock.now,
        outcome: PublishAttemptOutcome.uploading,
        accountId: 'channel-1',
        fingerprint: draft.media!.fingerprint,
        operation: PublishOperation.youtubeVideo,
        remoteId: 'video-crashed',
        confirmedBytes: 600000,
        state: PublishOperationState.processing,
        confirmedMetadata: stored.metadataSnapshot,
      ),
    );

    final restarted = await app();
    restarted.read(publishSchedulerProvider.notifier).start();
    final recovered = restarted.read(sqliteCacheProvider).getPublishJob(job.id)!;
    expect(recovered.attention, PublishJobAttention.reconciliation);
    expect(restarted.read(sqliteCacheProvider).publishJobLease(job.id).owner, isNull);
    final checked = await tick(restarted, job.id);
    expect(checked.state, PublishJobState.published);
    expect(checked.reconcileChecks, 1);
    expect(youtube.sessions, 0);
    expect(youtube.statusReads, 1);
  });

  test('YouTube receives the video now with publishAt and is confirmed public later', () async {
    final container = await app();
    final tooSoon = await container.read(publishQueueProvider.notifier).enqueue(
      draft: draft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      mode: PublishJobMode.platformScheduled,
      schedule: at(clock.now.add(const Duration(minutes: 10))),
      metadata: _metadata,
      isRu: false,
    );
    expect(tooSoon.issues.join(), contains('15 minutes'));

    final job = await enqueue(container, mode: PublishJobMode.platformScheduled);
    container.read(publishSchedulerProvider.notifier).start();
    final uploaded = await tick(container, job.id);
    expect(uploaded.state, PublishJobState.platformScheduled);
    final status = youtube.metadata.single['status'] as Map;
    expect(status['privacyStatus'], 'private');
    expect(
      DateTime.parse(status['publishAt'] as String),
      job.schedule.instantUtc,
    );
    expect(uploaded.nextRunUtc, job.schedule.instantUtc.add(const Duration(minutes: 2)));

    clock.pass(const Duration(hours: 1));
    await tick(container, job.id);
    final reads = youtube.statusReads;
    clock.pass(const Duration(hours: 2, minutes: 3));
    youtube.privacy = 'public';
    final published = await tick(container, job.id);
    expect(published.state, PublishJobState.published);
    expect(youtube.statusReads, reads + 1);
    expect(youtube.sessions, 1);
  });

  test('a paused queue, a changed file and a full disk stop before any request', () async {
    final container = await app();
    final job = await enqueue(container);
    final queue = container.read(publishQueueProvider.notifier);
    container.read(publishSchedulerProvider.notifier).start();
    queue.pauseQueue();
    clock.pass(const Duration(hours: 3));
    expect((await tick(container, job.id)).state, PublishJobState.due);
    expect(youtube.sessions, 0);

    freeSpace = 1024;
    queue.resumeQueue();
    final full = await tick(container, job.id);
    expect(full.attention, PublishJobAttention.insufficientSpace);
    expect(youtube.sessions, 0);

    freeSpace = null;
    queue.retryNow(job.id, isRu: false);
    await video.writeAsBytes([1], mode: FileMode.append);
    final changed = await tick(container, job.id);
    expect(changed.attention, PublishJobAttention.fileChanged);
    expect(youtube.sessions, 0);
  });

  test('cancelling a running transfer never ends in a second upload', () async {
    final container = await app();
    final job = await enqueue(container);
    final scheduler = container.read(publishSchedulerProvider.notifier)..start();
    youtube.holdChunks = Completer<void>();
    clock.pass(const Duration(hours: 3));
    await scheduler.tick();
    final cache = container.read(sqliteCacheProvider);
    for (var i = 0; i < 100 && youtube.sessions == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(cache.getPublishJob(job.id)!.state, PublishJobState.running);
    expect(
      container.read(publishQueueProvider.notifier).cancelJob(job.id).state,
      PublishJobState.cancelRequested,
    );
    await scheduler.idle().timeout(const Duration(seconds: 20));
    youtube.holdChunks!.complete();
    final stopped = cache.getPublishJob(job.id)!;
    expect(stopped.state, isNot(PublishJobState.published));
    expect(
      stopped.state == PublishJobState.cancelled ||
          stopped.attention == PublishJobAttention.reconciliation,
      isTrue,
    );
    clock.pass(const Duration(minutes: 5));
    await tick(container, job.id);
    expect(youtube.sessions, 1);
  });

  test('a reminder never contacts a platform', () async {
    final container = await app();
    final job = await enqueue(container, mode: PublishJobMode.reminder);
    container.read(publishSchedulerProvider.notifier).start();
    clock.pass(const Duration(hours: 3));
    expect((await tick(container, job.id)).state, PublishJobState.due);
    expect(
      container.read(publishQueueProvider.notifier).completeReminder(job.id).state,
      PublishJobState.manuallyCompleted,
    );
    expect(youtube.sessions + youtube.statusReads, 0);
  });

  test('Instagram publishing limit is read from content_publishing_limit', () async {
    final graph = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => graph.close(force: true));
    String? path;
    graph.listen((request) async {
      path = '${request.uri.path}?${request.uri.query}';
      request.response.write(
        jsonEncode({
          'data': [
            {
              'quota_usage': 100,
              'config': {'quota_total': 100, 'quota_duration': 86400},
            },
          ],
        }),
      );
      await request.response.close();
    });
    final client = OfficialPlatformApiClients(
      endpoints: PlatformEndpointsConfig(
        instagramApiBaseUrl: 'http://127.0.0.1:${graph.port}',
      ),
      credentials: SecureCredentialsService(),
      requestTimeout: const Duration(seconds: 3),
    );
    final quota = await client.instagramPublishingQuota(
      accessToken: 'token',
      accountId: '17841400000000',
    );
    expect(quota.used, 100);
    expect(quota.total, 100);
    expect(path, '/17841400000000/content_publishing_limit?fields=quota_usage%2Cconfig');
  });

  group('Windows ICU time zones', () {
    final zones = PublishTimeZones.instance;
    final skip = zones == null ? 'icu.dll is unavailable' : null;

    test('resolves exact, repeated and skipped wall times', () {
      final tz = zones!;
      final exact = tz.resolve('Europe/Berlin', DateTime.utc(2026, 12, 10, 18));
      expect(exact.kind, PublishWallTimeKind.exact);
      expect(exact.earlierUtc, DateTime.utc(2026, 12, 10, 17));
      expect(exact.earlierOffsetMinutes, 60);

      final repeated = tz.resolve('Europe/Berlin', DateTime.utc(2026, 10, 25, 2, 30));
      expect(repeated.kind, PublishWallTimeKind.ambiguous);
      expect(repeated.earlierUtc, DateTime.utc(2026, 10, 25, 0, 30));
      expect(repeated.laterUtc, DateTime.utc(2026, 10, 25, 1, 30));
      expect(repeated.earlierOffsetMinutes, 120);
      expect(repeated.laterOffsetMinutes, 60);
      expect(
        publishScheduleFor(tz, 'Europe/Berlin', DateTime.utc(2026, 10, 25, 2, 30)),
        isNull,
      );
      final later = publishScheduleFor(
        tz,
        'Europe/Berlin',
        DateTime.utc(2026, 10, 25, 2, 30),
        choice: PublishDstResolution.later,
      )!;
      expect(later.instantUtc, DateTime.utc(2026, 10, 25, 1, 30));
      expect(later.wallTime, '2026-10-25T02:30:00');

      final skipped = tz.resolve('Europe/Berlin', DateTime.utc(2026, 3, 29, 2, 30));
      expect(skipped.kind, PublishWallTimeKind.skipped);
      expect(skipped.earlierUtc, DateTime.utc(2026, 3, 29, 1));
      expect(
        publishScheduleFor(tz, 'Europe/Berlin', DateTime.utc(2026, 3, 29, 2, 30)),
        isNull,
      );
      expect(
        publishScheduleFor(
          tz,
          'Europe/Berlin',
          DateTime.utc(2026, 3, 29, 2, 30),
          choice: PublishDstResolution.shiftedForward,
        )!.instantUtc,
        DateTime.utc(2026, 3, 29, 1),
      );

      final ny = tz.resolve('America/New_York', DateTime.utc(2026, 11, 1, 1, 30));
      expect(ny.kind, PublishWallTimeKind.ambiguous);
      expect(ny.laterUtc.difference(ny.earlierUtc), const Duration(hours: 1));
    }, skip: skip);

    test('validates zones and lists the system zone', () {
      final tz = zones!;
      expect(tz.isValid('Mars/Base'), isFalse);
      expect(tz.isValid('Asia/Kolkata'), isTrue);
      expect(tz.isValid(tz.defaultZoneId), isTrue);
      expect(tz.zoneIds(), contains('America/New_York'));
      expect(tz.dataVersion, isNotNull);
      expect(() => tz.resolve('Mars/Base', DateTime.utc(2026)), throwsArgumentError);
      final local = tz.localize('Asia/Kolkata', DateTime.utc(2026, 6, 1, 12));
      expect(local.wall, DateTime.utc(2026, 6, 1, 17, 30));
      expect(local.offsetMinutes, 330);
    }, skip: skip);

    test('a schedule whose zone rules no longer match needs attention on start', () async {
      final container = await app();
      final job = await enqueue(container);
      final cache = container.read(sqliteCacheProvider);
      final stored = cache.getPublishJob(job.id)!;
      // As if Europe/Berlin had a different offset when the job was created.
      final wall = DateTime.utc(2026, 12, 20, 18);
      cache.savePublishJob(
        stored.copyWith(
          schedule: PublishSchedule(
            instantUtc: DateTime.utc(2026, 12, 20, 16),
            timeZoneId: 'Europe/Berlin',
            wallTime: publishWallTimeText(wall),
            offsetMinutes: 120,
          ),
        ),
        expectedRevision: stored.revision,
      );
      container.read(publishSchedulerProvider.notifier).start();
      final changed = cache.getPublishJob(job.id)!;
      expect(changed.attention, PublishJobAttention.timeZoneChanged);
      expect(
        currentInstantFor(zones, changed.schedule),
        DateTime.utc(2026, 12, 20, 17),
      );
    }, skip: skip);
  });
}
