import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_platform_adapter.dart';
import 'package:vexumi/integrations/tiktok_oauth_broker.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';

const _metadata = PublishMetadataDraft(
  title: 'Synthetic fixture',
  description: 'Local HTTP QA',
  hashtags: ['#fixture'],
  tags: ['keywords'],
  madeForKids: false,
  containsSyntheticMedia: true,
);
const _creator = TikTokCreatorInfo(
  username: 'qa_creator',
  nickname: 'QA Creator',
  privacyOptions: ['SELF_ONLY'],
  maxDurationSeconds: 60,
  commentDisabled: true,
  duetDisabled: false,
  stitchDisabled: true,
);

final class _FullTransferDisk extends IOOverrides {
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.basename(p.dirname(path)).startsWith('publish-transfer-')
        ? _PartialStagedFile(file)
        : file;
  }
}

class _PartialStagedFile implements File {
  _PartialStagedFile(this.file);

  final File file;

  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) {
    file.writeAsBytesSync([0]);
    throw FileSystemException(
      'Simulated full disk while writing the staged MP4',
      file.path,
      OSError('No space remaining', Platform.isWindows ? 112 : 28),
    );
  }

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late HttpServer server;
  late File video;
  late OfficialPlatformApiClients api;
  late String base;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vexumi-stage942-');
    video = File(p.join(directory.path, 'fixture.mp4'));
    final handle = await video.open(mode: FileMode.write);
    await handle.truncate(600000);
    await handle.close();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    api = OfficialPlatformApiClients(
      endpoints: PlatformEndpointsConfig(
        youtubeResumableUploadUrl: '$base/youtube/upload',
        youtubeApiBaseUrl: '$base/youtube',
        tiktokApiBaseUrl: '$base/tiktok',
      ),
      credentials: SecureCredentialsService(),
      requestTimeout: const Duration(seconds: 3),
    );
  });

  tearDown(() async {
    await server.close(force: true);
    await directory.delete(recursive: true);
  });

  test(
    'YouTube trusts acknowledged bytes and status-checks a lost final response',
    () async {
      var sessions = 0, expected = 0, probes = 0;
      final events = <PublishTransferEvent>[];
      final requests = <String>[];
      server.listen((req) async {
        final response = req.response;
        if (req.uri.path == '/youtube/upload') {
          sessions++;
          final json = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
          expect(json['status']['selfDeclaredMadeForKids'], false);
          expect(json['status']['containsSyntheticMedia'], true);
          expect(json['snippet']['tags'], ['keywords']);
          expect(json['snippet']['description'], 'Local HTTP QA\n\n#fixture');
          response.statusCode = 200;
          response.headers.set('location', '$base/session?secret=fixture');
        } else if (req.uri.path == '/youtube/videos') {
          expect(req.uri.queryParameters['id'], 'video_42');
          response.write(
            jsonEncode({
              'items': [
                {
                  'id': 'video_42',
                  'status': {'uploadStatus': 'processed'},
                },
              ],
            }),
          );
        } else {
          final range = req.headers.value('content-range')!;
          requests.add(range);
          await req.drain<void>();
          if (range.startsWith('bytes */')) {
            probes++;
            response.write(jsonEncode({'id': 'video_42'}));
          } else {
            final start = int.parse(
              RegExp(r'bytes (\d+)-').firstMatch(range)!.group(1)!,
            );
            expect(start, expected);
            if (start == 0) {
              expected = 120000;
            } else {
              expected += req.headers.contentLength;
            }
            if (expected == 600000) {
              // Commit the final upload, then lose the reply.
              final socket = await response.detachSocket(writeHeaders: false);
              socket.destroy();
              return;
            }
            response.statusCode = 308;
            response.headers.set('range', 'bytes=0-${expected - 1}');
          }
        }
        await response.close();
      });
      final result = await api.uploadToYouTubeResumable(
        accessToken: 'fixture_token',
        videoFile: video,
        draft: _metadata,
        onProgress: (_, _) {},
        isRu: false,
        record: events.add,
        automaticRetries: 1,
        inspectProcessing: true,
      );
      expect(result.operationState, PublishOperationState.published);
      expect(result.remoteVideoId, 'video_42');
      expect(sessions, 1);
      expect(probes, 1);
      expect(requests[1], startsWith('bytes 120000-'));
      expect(
        events.map((event) => event.bytes),
        containsAllInOrder([0, 120000, 600000]),
      );
    },
  );

  test(
    'expired YouTube session stays unresolved and never starts another insert',
    () async {
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        await req.drain<void>();
        req.response.statusCode = 404;
        await req.response.close();
      });
      final result = await api.uploadToYouTubeResumable(
        accessToken: 'fixture_token',
        videoFile: video,
        draft: _metadata,
        onProgress: (_, _) {},
        isRu: false,
        existingResumableSessionUri: '$base/expired?upload_id=hidden',
      );
      expect(
        result.operationState,
        PublishOperationState.reconciliationRequired,
      );
      expect(result.errorMessage, isNot(contains('upload_id')));
      expect(paths, ['/expired']);
    },
  );

  test('YouTube refreshes once on 401, honors 429 and reports 403', () async {
    var count = 0;
    server.listen((req) async {
      await req.drain<void>();
      count++;
      req.response.statusCode = switch (count) {
        1 => 401,
        2 => 429,
        _ => 403,
      };
      if (count > 1) {
        expect(req.headers.value('authorization'), 'Bearer refreshed');
      }
      req.response.headers.set('retry-after', '1');
      req.response.write('do not surface this bearer secret');
      await req.response.close();
    });
    final result = await api.uploadToYouTubeResumable(
      accessToken: 'original',
      videoFile: video,
      draft: _metadata,
      onProgress: (_, _) {},
      isRu: false,
      existingResumableSessionUri: '$base/session',
      automaticRetries: 2,
      refreshAccessToken: () async => 'refreshed',
    );
    expect(result.httpStatusCode, 403);
    expect(result.operationState, PublishOperationState.authorizationRequired);
    expect(result.errorMessage, isNot(contains('secret')));
    expect(count, 3);
    expect(publishRetryDelay('12', 0).inSeconds, 12);
    expect(publishRetryDelay('invalid', 2).inSeconds, 4);
  });

  test('TikTok inbox streams official chunk sizes and distinguishes delivery from publication', () async {
    final handle = await video.open(mode: FileMode.append);
    await handle.truncate(23000017);
    await handle.close();
    final ranges = <String>[];
    const id = 'v_inbox_file~v2.123456789';
    server.listen((req) async {
      final res = req.response;
      if (req.uri.path.endsWith('/inbox/video/init/')) {
        final payload = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        expect(payload.containsKey('post_info'), isFalse);
        expect(payload['source_info'], {
          'source': 'FILE_UPLOAD',
          'video_size': 23000017,
          'chunk_size': 10000000,
          'total_chunk_count': 2,
        });
        res.write(
          jsonEncode({
            'data': {
              'publish_id': id,
              'upload_url': '$base/upload?secret=test',
            },
            'error': {'code': 'ok'},
          }),
        );
      } else if (req.uri.path == '/upload') {
        expect(req.headers.value('authorization'), isNull);
        ranges.add(req.headers.value('content-range')!);
        final count = await req.fold<int>(
          0,
          (value, data) => value + data.length,
        );
        expect(count, req.headers.contentLength);
        res.statusCode = ranges.length == 2 ? 201 : 206;
      } else {
        expect(req.uri.path, endsWith('/status/fetch/'));
        expect(
          jsonDecode(await utf8.decoder.bind(req).join())['publish_id'],
          id,
        );
        res.write(
          jsonEncode({
            'data': {'status': 'SEND_TO_USER_INBOX'},
            'error': {'code': 'ok'},
          }),
        );
      }
      await res.close();
    });
    final result = await api.uploadToTikTokContentPostingApi(
      accessToken: 'local_token',
      videoFile: video,
      draft: _metadata,
      onProgress: (_, _) {},
      isRu: false,
      operation: PublishOperation.tiktokInbox,
    );
    expect(result.tiktokPublishId, id);
    expect(
      result.operationState,
      PublishOperationState.deliveredToPlatformDraft,
    );
    expect(result.remoteUrl, isNull);
    expect(ranges, [
      'bytes 0-9999999/23000017',
      'bytes 10000000-23000016/23000017',
    ]);
  });

  test('TikTok refuses a visibility or interaction invalidated by fresh creator info', () async {
    var init = 0;
    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path.endsWith('creator_info/query/')) {
        req.response.write(
          jsonEncode({
            'error': {'code': 'ok'},
            'data': {
              'creator_username': _creator.username,
              'creator_nickname': _creator.nickname,
              'privacy_level_options': ['SELF_ONLY'],
              'max_video_post_duration_sec': 60,
              'comment_disabled': true,
              'duet_disabled': true,
              'stitch_disabled': false,
            },
          }),
        );
      } else {
        init++;
      }
      await req.response.close();
    });
    final result = await api.uploadToTikTokContentPostingApi(
      accessToken: 'token',
      videoFile: video,
      draft: _metadata,
      onProgress: (_, _) {},
      isRu: false,
      durationUs: 1000000,
      options: const TikTokPostOptions(
        creator: _creator,
        privacy: 'SELF_ONLY',
        consent: true,
        comments: true,
      ),
    );
    expect(result.operationState, PublishOperationState.validationRequired);
    expect(init, 0);
    final stopped = AiCancellationToken()..cancel();
    final cancelled = await api.uploadToTikTokContentPostingApi(
      accessToken: 'token',
      videoFile: video,
      draft: _metadata,
      onProgress: (_, _) {},
      isRu: false,
      operation: PublishOperation.tiktokInbox,
      cancelToken: stopped,
    );
    expect(cancelled.operationState, PublishOperationState.cancelled);
    expect(init, 0);
  });

  test('OAuth broker exchanges and refreshes without a client secret or raw errors', () async {
    final grants = <String>[];
    server.listen((req) async {
      final form = Uri.splitQueryString(await utf8.decoder.bind(req).join());
      grants.add(form['grant_type']!);
      expect(req.uri.path, '/broker/token');
      expect(form.containsKey('client_secret'), isFalse);
      if (grants.length == 1) {
        expect(form['code_verifier'], 'synthetic-verifier');
        req.response.write(
          jsonEncode({
            'access_token': 'synthetic-access',
            'refresh_token': 'synthetic-refresh',
            'scope': 'user.info.basic,video.upload',
            'expires_in': 300,
          }),
        );
      } else {
        expect(form['refresh_token'], 'synthetic-refresh');
        req.response.statusCode = 403;
        req.response.write(
          'synthetic-refresh echoed by a misconfigured broker',
        );
      }
      await req.response.close();
    });
    final broker = HttpTikTokOAuthBroker(Uri.parse('$base/broker'), api);
    final result = await broker.exchange(
      clientKey: 'test',
      code: 'local-code',
      redirectUri: 'http://127.0.0.1:1234/callback',
      verifier: 'synthetic-verifier',
      isRu: false,
    );
    expect(result.bundle?.scopes, ['user.info.basic', 'video.upload']);
    final refresh = await broker.refresh(
      clientKey: 'test',
      refreshToken: result.bundle!.refreshToken!,
      isRu: false,
    );
    expect(refresh.error, isNot(contains('synthetic-refresh')));
    expect(grants, ['authorization_code', 'refresh_token']);
    expect(
      HttpTikTokOAuthBroker.accepts(Uri.parse('http://example.invalid/broker')),
      isFalse,
    );
  });

  test(
    'desktop OAuth rejects a mismatched callback state before code exchange',
    () async {
      var calls = 0;
      server.listen((req) async {
        calls++;
        req.response.statusCode = 500;
        await req.response.close();
      });
      final cache = SqliteCacheService();
      await cache.init(overrideDirectory: directory.path);
      final container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          platformEndpointsProvider.overrideWithValue(
            PlatformEndpointsConfig(
              googleAuthorizeUrl: '$base/auth',
              googleTokenUrl: '$base/token',
            ),
          ),
          platformOAuthBrowserProvider.overrideWithValue((auth) async {
            final callback = Uri.parse(auth.queryParameters['redirect_uri']!)
                .replace(
                  queryParameters: {
                    'code': 'wrong-code',
                    'state': 'wrong-state',
                  },
                );
            final client = HttpClient();
            try {
              final response = await (await client.getUrl(callback)).close();
              expect(response.statusCode, 400);
              await response.drain<void>();
            } finally {
              client.close(force: true);
            }
          }),
        ],
      );
      await container
          .read(platformIntegrationsProvider.notifier)
          .connectYouTubeOAuth(
            clientId: 'client',
            launchBrowserFlow: true,
            isRu: false,
          );
      expect(
        container.read(platformIntegrationsProvider).errorBanner,
        contains('state mismatch'),
      );
      expect(
        container.read(platformIntegrationsProvider).youtube.connected,
        isFalse,
      );
      expect(calls, 0);
      container.dispose();
      cache.dispose();
    },
  );

  test('one saved draft preserves independent platform results and blocks duplicate delivery', () async {
    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: cache.cacheRootPath);
    vault.setSecret('youtube.access_token', 'isolated-youtube-token');
    vault.setSecret('youtube.channel_id', 'youtube-fixture');
    vault.setSecret(
      'youtube.scopes',
      'https://www.googleapis.com/auth/youtube.upload',
    );
    vault.setSecret('tiktok.access_token', 'isolated-tiktok-token');
    vault.setSecret('tiktok.open_id', 'tiktok-fixture');
    vault.setSecret('tiktok.scopes', 'video.upload');
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        secureCredentialsProvider.overrideWithValue(vault),
        platformEndpointsProvider.overrideWithValue(api.endpoints),
      ],
    );
    addTearDown(() {
      container.dispose();
      cache.dispose();
    });
    var publisher = container.read(platformIntegrationsProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    final fingerprint = await PublishFileFingerprint.read(video.path);
    final media = VerifiedPublishMedia(
      fingerprint: fingerprint,
      container: 'mp4',
      width: 720,
      height: 1280,
      hasVideo: true,
      hasAudio: false,
      videoCodec: 'h264',
      fpsNum: 30,
      fpsDen: 1,
      videoDurationUs: 5000000,
    );
    final draft = PublishDraft(
      id: 'shared-draft',
      name: 'Synthetic targets',
      sourceProjectId: 'project',
      filePath: video.path,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      destinations: const {
        PublishDestination.youtubeVideo,
        PublishDestination.tiktok,
      },
      preparation: PublishPreparation.verified,
      media: media,
    );
    var youtubeSessions = 0, tiktokSessions = 0, statusProbes = 0;
    var committedBytes = 0;
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      switch (request.uri.path) {
        case '/youtube/upload':
          youtubeSessions++;
          response.headers.set(
            'location',
            '$base/session?upload_id=never-store-in-sqlite',
          );
        case '/session':
          final range = request.headers.value('content-range')!;
          if (range.startsWith('bytes */')) {
            statusProbes++;
            response.statusCode = 308;
            response.headers.set('range', 'bytes=0-${committedBytes - 1}');
            break;
          }
          final end = int.parse(
            RegExp(r'-(\d+)/').firstMatch(range)!.group(1)!,
          );
          committedBytes = end + 1;
          if (end + 1 < fingerprint.size) {
            response.statusCode = 308;
            response.headers.set('range', 'bytes=0-$end');
          } else {
            response.write(jsonEncode({'id': 'shared_video_id'}));
          }
        case '/youtube/videos':
          response.write(
            jsonEncode({
              'items': [
                {
                  'id': 'shared_video_id',
                  'status': {'uploadStatus': 'processed'},
                },
              ],
            }),
          );
        case '/tiktok/post/publish/inbox/video/init/':
          tiktokSessions++;
          response.statusCode = 403;
        default:
          response.statusCode = 404;
      }
      await response.close();
    });
    Future<PublishAttempt?> send(
      PublishDestination d,
      PublishOperation operation,
      String id, [
      PublishDraft? target,
    ]) => publisher.executePublishOperation(
      draft: target ?? draft,
      destination: d,
      operation: operation,
      attemptId: id,
      metadata: _metadata,
      isRu: false,
      onUpdate: (_) {},
    );
    final stopped = await publisher.executePublishOperation(
      draft: draft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      attemptId: 'youtube',
      metadata: _metadata,
      isRu: false,
      onUpdate: (attempt) {
        if (attempt.state == PublishOperationState.uploading &&
            attempt.confirmedBytes > 0) {
          publisher.stopPublicationTransfer();
        }
      },
    );
    expect(stopped?.state, PublishOperationState.reconciliationRequired);
    expect(stopped?.confirmedBytes, 256 * 1024);
    expect(
      stopped?.history.map((entry) => entry.state),
      contains(PublishOperationState.cancellationRequested),
    );
    expect(
      vault.getSecret('publishing.session.youtube'),
      contains('upload_id='),
    );
    final restoredCache = SqliteCacheService();
    await restoredCache.init(overrideDirectory: directory.path);
    final restoredVault = SecureCredentialsService();
    final restored = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(restoredCache),
        secureCredentialsProvider.overrideWithValue(restoredVault),
        platformEndpointsProvider.overrideWithValue(api.endpoints),
      ],
    );
    addTearDown(() {
      restored.dispose();
      restoredCache.dispose();
    });
    publisher = restored.read(platformIntegrationsProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    final restoredDraft = restoredCache.getPublishDrafts().single;
    final previous = restoredCache.getPublishAttempts(draft.id).single;
    final replacement = await video.open(mode: FileMode.writeOnlyAppend);
    await replacement.writeByte(1);
    await replacement.close();
    final changed = await publisher.executePublishOperation(
      draft: restoredDraft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      attemptId: 'changed-file',
      metadata: _metadata,
      isRu: false,
      onUpdate: (_) {},
      prior: previous,
    );
    expect(changed?.state, PublishOperationState.validationRequired);
    expect(changed?.blocksNewDelivery, isTrue);
    expect(statusProbes, 0);
    final repair = await video.open(mode: FileMode.writeOnlyAppend);
    await repair.truncate(fingerprint.size);
    await repair.close();
    await video.setLastModified(
      DateTime.fromMicrosecondsSinceEpoch(fingerprint.modifiedUs),
    );
    final diskFull = await IOOverrides.runWithIOOverrides(
      () => publisher.executePublishOperation(
        draft: restoredDraft,
        destination: PublishDestination.youtubeVideo,
        operation: PublishOperation.youtubeVideo,
        attemptId: 'must-not-start-a-second-attempt',
        metadata: _metadata,
        isRu: false,
        onUpdate: (_) {},
        prior: changed,
      ),
      _FullTransferDisk(),
    );
    expect(diskFull?.state, PublishOperationState.reconciliationRequired);
    expect(diskFull?.blocksNewDelivery, isTrue);
    expect(diskFull?.confirmedBytes, 256 * 1024);
    expect(
      diskFull?.history.last.error,
      'Not enough free disk space to prepare the MP4 for transfer.',
    );
    expect(statusProbes, 0);
    expect(restoredVault.getSecret('publishing.session.youtube'), isNotNull);
    expect(
      (await PublishFileFingerprint.read(video.path)).matches(fingerprint),
      isTrue,
    );
    expect(
      Directory(cache.cacheRootPath!).listSync().where(
        (file) => p.basename(file.path).startsWith('publish-transfer-'),
      ),
      isEmpty,
    );
    final youtube = await publisher.executePublishOperation(
      draft: restoredDraft,
      destination: PublishDestination.youtubeVideo,
      operation: PublishOperation.youtubeVideo,
      attemptId: 'must-not-start-a-second-attempt',
      metadata: _metadata,
      isRu: false,
      onUpdate: (_) {},
      prior: diskFull,
    );
    expect(youtube?.state, PublishOperationState.published);
    expect(statusProbes, 1);
    final tiktok = await send(
      PublishDestination.tiktok,
      PublishOperation.tiktokInbox,
      'tiktok',
    );
    expect(tiktok?.state, PublishOperationState.authorizationRequired);
    expect(
      await send(
        PublishDestination.youtubeVideo,
        PublishOperation.youtubeVideo,
        'duplicate',
      ),
      isNull,
    );
    expect(tiktokSessions, 1);
    expect(youtubeSessions, 1);
    expect(
      cache.getPublishAttempts(draft.id).map((e) => e.id),
      unorderedEquals(['youtube', 'tiktok']),
    );
    final uploaded = cache
        .getPublishAttempts(draft.id)
        .firstWhere((entry) => entry.id == 'youtube');
    expect(
      uploaded.history.map((event) => event.state),
      containsAllInOrder([
        PublishOperationState.draft,
        PublishOperationState.ready,
        PublishOperationState.uploading,
        PublishOperationState.processing,
        PublishOperationState.published,
      ]),
    );
    expect(
      jsonEncode(uploaded.toJson()),
      isNot(contains('never-store-in-sqlite')),
    );
    expect(restoredVault.getSecret('publishing.session.youtube'), isNull);
    expect(
      Directory(cache.cacheRootPath!).listSync().where(
        (file) => p.basename(file.path).startsWith('publish-transfer-'),
      ),
      isEmpty,
    );
  });

  test(
    'scopes are route-specific and history persists across database reopen',
    () async {
      const account = PlatformAccountStatus(
        platform: ContentPlatform.tiktok,
        connected: true,
        userId: 'account',
        scopes: ['video.upload'],
      );
      const adapter = TikTokPublishAdapter();
      expect(adapter.authorized(account, PublishOperation.tiktokInbox), isTrue);
      expect(
        adapter.authorized(account, PublishOperation.tiktokDirectPost),
        isFalse,
      );
      final cache = SqliteCacheService();
      await cache.init(overrideDirectory: directory.path);
      final fingerprint = await PublishFileFingerprint.read(video.path);
      final attempt =
          PublishAttempt(
                id: 'x',
                draftId: 'draft',
                destination: PublishDestination.youtubeVideo,
                startedAt: DateTime.utc(2026),
                outcome: PublishAttemptOutcome.uploading,
                accountId: 'isolated',
                operation: PublishOperation.youtubeVideo,
                fingerprint: fingerprint,
                confirmedMetadata: const {
                  'title': 'Confirmed title',
                  'madeForKids': false,
                },
              )
              .advance(PublishOperationState.ready)
              .advance(PublishOperationState.uploading, bytes: 59)
              .advance(
                PublishOperationState.reconciliationRequired,
                id: 'video_42',
                error: 'Interrupted',
                httpStatus: 503,
              );
      cache.savePublishAttempt(attempt);
      final path = p.join(cache.cacheRootPath!, 'vexumi_cache.db');
      cache.dispose();
      final reopened = SqliteCacheService();
      await reopened.init(overrideDirectory: directory.path);
      expect(
        reopened.getPublishAttempts('draft').single.toJson(),
        attempt.toJson(),
      );
      expect(reopened.getPublishAttempts('other'), isEmpty);
      expect(
        latin1.decode(await File(path).readAsBytes()),
        isNot(contains('upload_id')),
      );
      reopened.dispose();
    },
  );
}
