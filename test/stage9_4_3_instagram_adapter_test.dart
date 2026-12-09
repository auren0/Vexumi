import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/ai/vexumi_ai_service.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_platform_adapter.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';

import 'publish_mp4_fixture.dart';

const _fixtureToken = 'local-broker-page-token';
const _destination = PublishDestination.instagramReels;
const _operation = PublishOperation.instagramReels;
const _declared = PublishMetadataDraft(
  title: 'Unused Instagram title',
  description: 'Live form must not override the draft snapshot.',
  hashtags: [],
);

class _MetaFixture {
  _MetaFixture(this.server);

  final HttpServer server;
  final calls = <String>[];
  final createBodies = <Map<String, dynamic>>[];
  late String state;
  late String challenge;
  bool wrongState = false;
  bool unauthorizedRenewal = false;
  bool pending = false;
  bool missingScopes = false;
  bool personalAccount = false;
  bool pageCanPublish = true;
  bool shortExpiry = false;
  bool foreignUpload = false;
  bool lostPublish = false;
  bool holdUpload = false;
  bool loseContainer = false;
  int? createHttp;
  int? statusHttp;
  String retryAfter = '0';
  String containerStatus = 'FINISHED';
  String? receivedHash;
  final uploadStarted = Completer<void>();
  final releaseUpload = Completer<void>();

  String get url => 'http://127.0.0.1:${server.port}';

  Map<String, Object> account({bool renewing = false}) => {
    'account_id': '123',
    'page_id': '456',
    'page_can_publish': pageCanPublish,
    'account_type': personalAccount ? 'PERSONAL' : 'CREATOR',
    'username': 'loopback',
    'access_token': _fixtureToken,
    'expires_at': DateTime.now()
        .toUtc()
        .add(Duration(seconds: shortExpiry && !renewing ? 32 : 3600))
        .toIso8601String(),
    'scopes': [
      'instagram_basic',
      'pages_read_engagement',
      if (!missingScopes) 'instagram_content_publish',
    ],
  };

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    calls.add('${request.method} $path');
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    if (path == '/upload/100') {
      expect(auth, 'OAuth $_fixtureToken');
      expect(request.headers.value('offset'), '0');
      expect(
        int.parse(request.headers.value('file_size')!),
        request.contentLength,
      );
      receivedHash = (await sha256.bind(request).single).toString();
      if (!uploadStarted.isCompleted) uploadStarted.complete();
      if (holdUpload) await releaseUpload.future;
      response.write(jsonEncode({'success': true}));
      await response.close();
      return;
    }

    final raw = await utf8.decoder.bind(request).join();
    final body = raw.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    Map<String, Object> data = {};
    switch (path) {
      case '/broker/authorize':
        state = body['state'] as String;
        challenge = body['code_challenge'] as String;
        expect(body['code_challenge_method'], 'S256');
        data = {'state': state, 'authorization_url': '$url/consent'};
      case '/broker/token':
        expect(body['state'], state);
        final digest = sha256.convert(
          ascii.encode(body['code_verifier'] as String),
        );
        expect(base64Url.encode(digest.bytes).replaceAll('=', ''), challenge);
        response.statusCode = pending ? 202 : 200;
        data = {
          'state': wrongState ? 'other-state' : state,
          if (!pending) ...account(),
        };
      case '/broker/renew':
        expect(auth, 'Bearer $_fixtureToken');
        expect(body['account_id'], '123');
        if (unauthorizedRenewal) {
          response.statusCode = 401;
          data = {'error': 'Access revoked: $_fixtureToken'};
        } else {
          data = account(renewing: true);
        }
      case '/broker/revoke':
        expect(auth, 'Bearer $_fixtureToken');
      case '/graph/123/media':
        expect(auth, 'Bearer $_fixtureToken');
        createBodies.add(body);
        if (loseContainer) {
          await (await response.detachSocket()).close();
          return;
        }
        response.statusCode = createHttp ?? 200;
        data = createHttp == null
            ? {
                'id': '100',
                'uri': foreignUpload ? '$url/foreign' : '$url/upload/100',
              }
            : {
                'error': {'message': 'Provider echo: $_fixtureToken'},
              };
      case '/graph/100':
        expect(auth, 'Bearer $_fixtureToken');
        expect(request.uri.queryParameters, {'fields': 'status_code'});
        response.statusCode = statusHttp ?? 200;
        if (statusHttp == 429) response.headers.set('retry-after', retryAfter);
        statusHttp = null;
        data = {'status_code': containerStatus};
      case '/graph/123/media_publish':
        expect(auth, 'Bearer $_fixtureToken');
        expect(body, {'creation_id': '100'});
        if (lostPublish) {
          await (await response.detachSocket()).close();
          return;
        }
        data = {'id': '200'};
      case '/graph/200':
        expect(auth, 'Bearer $_fixtureToken');
        data = {'permalink': 'https://www.instagram.com/reel/loopback/'};
      default:
        fail('Unexpected local request $path');
    }
    response.write(jsonEncode(data));
    await response.close();
  }
}

void main() {
  late Directory root;
  late File video;
  late VerifiedPublishMedia media;
  late _MetaFixture meta;
  late SqliteCacheService cache;
  late SecureCredentialsService vault;
  late ProviderContainer container;
  late PlatformIntegrationsNotifier publisher;
  late List<Uri> browser;
  late PublishDraft draft;

  Future<void> open({bool configured = true}) async {
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: root.path);
    vault = SecureCredentialsService();
    await vault.init(overrideDirectory: cache.cacheRootPath);
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        secureCredentialsProvider.overrideWithValue(vault),
        instagramOAuthBrokerUriProvider.overrideWithValue(
          configured ? Uri.parse('${meta.url}/broker') : null,
        ),
        platformOAuthBrowserProvider.overrideWithValue(
          (uri) async => browser.add(uri),
        ),
        platformEndpointsProvider.overrideWithValue(
          PlatformEndpointsConfig(
            instagramApiBaseUrl: '${meta.url}/graph',
            instagramUploadBaseUrl: '${meta.url}/upload',
          ),
        ),
      ],
    );
    publisher = container.read(platformIntegrationsProvider.notifier);
    await publisher.instagramAvailability();
  }

  Future<void> authorize() async {
    expect(
      await publisher.beginInstagramAuthorization(),
      InstagramAuthorization.pending,
    );
    expect(browser.last, Uri.parse('${meta.url}/consent'));
    expect(
      await publisher.completeInstagramAuthorization(),
      InstagramAuthorization.ready,
    );
  }

  Future<PublishAttempt?> deliver({
    String id = 'instagram-attempt',
    bool confirmed = true,
    PublishAttempt? prior,
    PublishDraft? from,
    void Function(PublishAttempt)? onUpdate,
  }) => publisher.executePublishOperation(
    draft: from ?? draft,
    destination: _destination,
    operation: _operation,
    attemptId: id,
    metadata: _declared,
    confirmed: confirmed,
    instagram: const InstagramReelsOptions(
      thumbnailOffsetMs: 1200,
      isAiGenerated: true,
    ),
    isRu: false,
    prior: prior,
    onUpdate: onUpdate ?? (_) {},
  );

  void expectCleanDisk() {
    expect(
      Directory(cache.cacheRootPath!).listSync().where(
        (entry) => p.basename(entry.path).startsWith('publish-transfer-'),
      ),
      isEmpty,
    );
    expect(
      File(p.join(cache.cacheRootPath!, 'vexumi_cache.db'))
          .readAsStringSync(encoding: latin1),
      isNot(contains(_fixtureToken)),
    );
  }

  setUpAll(() async {
    final fixtureRoot = await Directory.systemTemp.createTemp(
      'vexumi-ig-media-',
    );
    addTearDown(() => fixtureRoot.delete(recursive: true));
    video = File(p.join(fixtureRoot.path, 'reel.mp4'));
    final result = await Process.run(mediaTool('ffmpeg'), [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=180x320:rate=30',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=48000',
      '-t',
      '3.2',
      '-c:v',
      Platform.isWindows ? 'libopenh264' : 'libx264',
      '-c:a',
      'aac',
      '-b:a',
      '128k',
      '-movflags',
      '+faststart',
      video.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    media = await VerifiedPublishMedia.probe(video.path);
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vexumi-ig-');
    meta = _MetaFixture(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    meta.server.listen(meta.handle);
    browser = [];
    final now = DateTime.now();
    draft = PublishDraft(
      id: 'draft',
      name: 'Local Reel',
      sourceProjectId: 'fixture',
      createdAt: now,
      updatedAt: now,
      filePath: video.path,
      media: media,
      preparation: PublishPreparation.verified,
      destinations: const {_destination},
      metadata: const PublishMetadata(
        common: {
          PublishField.description: 'Inherited caption',
          PublishField.hashtags: '#default',
        },
        overrides: {
          _destination: {PublishField.hashtags: ''},
        },
      ),
    );
    await open();
  });

  tearDown(() async {
    if (!meta.releaseUpload.isCompleted) meta.releaseUpload.complete();
    await meta.server.close(force: true);
    container.dispose();
    cache.dispose();
    await root.delete(recursive: true);
  });

  test('Reels compatibility uses measured MP4 parameters', () {
    const adapter = InstagramPublishAdapter();
    expect(
      adapter.checkMedia(_destination, media),
      PublishFileCompatibility.needsReview,
    );
    for (final incompatible in <Map<String, dynamic>>[
      {'width': 1921},
      {'height': 1},
      {'fpsNum': 15, 'fpsDen': 1},
      {'container': 'mkv'},
      {'videoCodec': 'mpeg4'},
      {'audioCodec': 'opus'},
      {'sampleRate': 96000},
      {'channels': 3},
      {'videoDurationUs': 2999999},
      {'videoDurationUs': 900000001},
      {
        'fingerprint': {...media.fingerprint.toJson(), 'size': 300000001},
      },
    ]) {
      final candidate = VerifiedPublishMedia.fromJson({
        ...media.toJson(),
        ...incompatible,
      });
      expect(
        adapter.checkMedia(_destination, candidate),
        PublishFileCompatibility.incompatible,
        reason: incompatible.toString(),
      );
    }
  });

  test(
    'missing configuration and explicit confirmation make no HTTP requests',
    () async {
      container.dispose();
      cache.dispose();
      await open(configured: false);
      expect(
        await publisher.instagramAvailability(),
        InstagramAuthorization.configurationRequired,
      );
      expect(await deliver(confirmed: false), isNull);
      expect(
        (await deliver())?.state,
        PublishOperationState.configurationRequired,
      );
      expect(meta.calls, isEmpty);
      expect(PublishDestination.instagramReels.isLocalOnly, isTrue);
    },
  );

  test(
    'OAuth rejects state mismatch, missing scopes and personal profiles',
    () async {
      meta.wrongState = true;
      expect(
        await publisher.beginInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.stateMismatch,
      );
      meta.wrongState = false;
      meta.missingScopes = true;
      expect(
        await publisher.beginInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.authorizationRequired,
      );
      meta.missingScopes = false;
      meta.personalAccount = true;
      expect(
        await publisher.beginInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.authorizationRequired,
      );
      meta.personalAccount = false;
      meta.pageCanPublish = false;
      expect(
        await publisher.beginInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.authorizationRequired,
      );
      meta.pageCanPublish = true;
      meta.pending = true;
      expect(
        await publisher.beginInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.pending,
      );
      meta.pending = false;
      expect(
        await publisher.completeInstagramAuthorization(),
        InstagramAuthorization.ready,
      );
      expect((await publisher.instagramAccountStatus()).userId, '123');
      expect(await publisher.disconnectInstagram(), isTrue);
      expect(
        await publisher.instagramAvailability(),
        InstagramAuthorization.authorizationRequired,
      );
    },
  );

  test(
    'expiry renews through the broker; revoked access removes the token',
    () async {
      meta.shortExpiry = true;
      await authorize();
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(
        await publisher.instagramAvailability(),
        InstagramAuthorization.authorizationRequired,
      );
      expect((await deliver())?.state, PublishOperationState.published);
      expect(meta.calls, contains('POST /broker/renew'));
      meta.unauthorizedRenewal = true;
      expect(
        await publisher.refreshPlatformToken(ContentPlatform.instagram),
        isFalse,
      );
      expect((await publisher.instagramAccountStatus()).connected, isFalse);
    },
  );

  test('stages the real MP4, resumes processing after restart and blocks duplicate drafts', () async {
    await authorize();
    cache.savePublishAttempt(
      PublishAttempt(
        id: 'existing-youtube',
        draftId: draft.id,
        destination: PublishDestination.youtubeVideo,
        startedAt: draft.createdAt,
        outcome: PublishAttemptOutcome.succeeded,
        state: PublishOperationState.published,
        remoteId: 'youtube-fixture',
      ),
    );
    meta.containerStatus = 'IN_PROGRESS';
    final waiting = (await deliver())!;
    expect(waiting.state, PublishOperationState.processing);
    expect(waiting.containerId, '100');
    expect(waiting.remoteId, isNull);
    expect(waiting.confirmedBytes, media.fingerprint.size);
    expect(meta.receivedHash, media.fingerprint.sha256Hex);
    expect(await media.matchesFile(video.path), isTrue);
    expect(meta.createBodies.single, {
      'media_type': 'REELS',
      'upload_type': 'resumable',
      'caption': 'Inherited caption',
      'thumb_offset': 1200,
      'is_ai_generated': true,
    });
    expectCleanDisk();
    container.dispose();
    cache.dispose();
    await open();
    expect(
      await publisher.instagramAvailability(),
      InstagramAuthorization.ready,
      reason: 'DPAPI restored the authorization without a new login',
    );
    final restored = cache
        .getPublishAttempts(draft.id)
        .firstWhere((a) => a.id == waiting.id);
    meta.containerStatus = 'FINISHED';
    final done = (await deliver(
      prior: restored,
      from: draft.copyWith(
        metadata: const PublishMetadata(
          common: {PublishField.description: 'New caption'},
        ),
      ),
    ))!;
    expect(done.state, PublishOperationState.published);
    expect(done.remoteId, '200');
    expect(done.containerId, '100');
    expect(done.permalink, 'https://www.instagram.com/reel/loopback/');
    expect(done.confirmedMetadata['description'], 'Inherited caption');
    expect(
      done.history.map((entry) => entry.state),
      containsAllInOrder([
        PublishOperationState.processing,
        PublishOperationState.readyToPublish,
        PublishOperationState.publishing,
        PublishOperationState.published,
      ]),
    );
    expect(
      await deliver(
        id: 'new-attempt',
        from: draft.copyWith(id: 'new-draft'),
      ),
      isNull,
    );
    expect(
      meta.calls.where((line) => line == 'POST /graph/123/media_publish'),
      hasLength(1),
    );
    expect(meta.createBodies, hasLength(1));
    expect(
      cache
          .getPublishAttempts(draft.id)
          .firstWhere((a) => a.id == 'existing-youtube')
          .remoteId,
      'youtube-fixture',
    );
    expectCleanDisk();
  }, skip: !Platform.isWindows);

  test('losing publish response never resends, even when FINISHED changes to PUBLISHED', () async {
    await authorize();
    meta.lostPublish = true;
    final uncertain = (await deliver())!;
    expect(uncertain.state, PublishOperationState.reconciliationRequired);
    expect(uncertain.remoteId, isNull);
    expect(
      (await deliver(prior: uncertain))?.state,
      PublishOperationState.reconciliationRequired,
    );
    meta.containerStatus = 'PUBLISHED';
    final latest = cache.getPublishAttempts(draft.id).single;
    final reconciled = (await deliver(prior: latest))!;
    expect(reconciled.state, PublishOperationState.reconciliationRequired);
    expect(reconciled.history.last.error, contains('confirms publication'));
    expect(await deliver(id: 'duplicate'), isNull);
    expect(
      meta.calls.where((call) => call.endsWith('/media_publish')),
      hasLength(1),
    );
    expectCleanDisk();
  });

  test(
    'local stop leaves container recoverable and a replaced MP4 blocks resume',
    () async {
      await authorize();
      meta.holdUpload = true;
      final pending = deliver();
      await meta.uploadStarted.future;
      publisher.stopPublicationTransfer();
      meta.releaseUpload.complete();
      final stopped = (await pending)!;
      expect(stopped.state, PublishOperationState.reconciliationRequired);
      expect(stopped.containerId, '100');
      expect(
        stopped.history.map((event) => event.state),
        contains(PublishOperationState.cancellationRequested),
      );
      expectCleanDisk();
      final substituted = File(p.join(root.path, 'replaced.mp4'));
      final bytes = await video.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await substituted.writeAsBytes(bytes);
      await substituted.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(media.fingerprint.modifiedUs),
      );
      final before = meta.calls.length;
      final rejected = (await deliver(
        prior: stopped,
        from: draft.copyWith(filePath: substituted.path),
      ))!;
      expect(rejected.state, PublishOperationState.validationRequired);
      expect(meta.calls, hasLength(before));
      final recovered = (await deliver(prior: rejected))!;
      expect(recovered.state, PublishOperationState.published);
      expect(
        meta.calls.where((call) => call == 'POST /upload/100'),
        hasLength(1),
      );
      expectCleanDisk();
    },
  );

  for (final terminal in ['ERROR', 'EXPIRED']) {
    test(
      'terminal unpublished container $terminal permits a new confirmed attempt',
      () async {
        await authorize();
        meta.containerStatus = terminal;
        final failed = (await deliver())!;
        expect(failed.state, PublishOperationState.failed);
        expect(failed.blocksNewDelivery, isFalse);
        meta.containerStatus = 'FINISHED';
        expect(
          (await deliver(id: 'verified-retry'))?.state,
          PublishOperationState.published,
        );
        expect(meta.createBodies, hasLength(2));
        expectCleanDisk();
      },
    );
  }

  test(
    'HTTP 429 and 5xx retry read-only status, respecting Retry-After',
    () async {
      await authorize();
      meta.statusHttp = 429;
      meta.retryAfter = '90';
      final waiting = (await deliver())!;
      expect(waiting.state, PublishOperationState.reconciliationRequired);
      expect(waiting.history.last.error, contains('90 seconds'));
      expect(
        meta.calls.where((call) => call == 'GET /graph/100'),
        hasLength(1),
      );
      meta.statusHttp = 503;
      expect(
        (await deliver(prior: waiting))?.state,
        PublishOperationState.published,
      );
      expect(
        meta.calls.where((call) => call == 'GET /graph/100'),
        hasLength(3),
      );
      expect(meta.createBodies, hasLength(1));
      expectCleanDisk();
    },
  );

  for (final code in [401, 403]) {
    test(
      'HTTP $code is authorization required and response secrets are discarded',
      () async {
        await authorize();
        meta.createHttp = code;
        final denied = (await deliver())!;
        expect(denied.state, PublishOperationState.authorizationRequired);
        expect(denied.history.last.error, 'Instagram HTTP $code.');
        expect((await publisher.instagramAccountStatus()).connected, isFalse);
        expectCleanDisk();
      },
    );
  }

  test(
    'an untrusted upload URL and a lost container response are never replayed',
    () async {
      await authorize();
      meta.foreignUpload = true;
      final blocked = (await deliver())!;
      expect(blocked.state, PublishOperationState.reconciliationRequired);
      expect(meta.calls.any((call) => call.contains('/foreign')), isFalse);
      meta.loseContainer = true;
      final otherVideo = VerifiedPublishMedia.fromJson({
        ...media.toJson(),
        'fingerprint': media.fingerprint.toJson(),
      });
      // Same fingerprint and account must remain blocked even through a second draft.
      expect(
        await deliver(
          id: 'new-id',
          from: draft.copyWith(id: 'other', media: otherVideo),
        ),
        isNull,
      );
      expect(meta.createBodies, hasLength(1));
      expectCleanDisk();
    },
  );

  test('lost container response stays unresolved across checks', () async {
    await authorize();
    meta.loseContainer = true;
    final lost = (await deliver())!;
    expect(lost.state, PublishOperationState.reconciliationRequired);
    expect(lost.containerId, isNull);
    expect(
      (await deliver(prior: lost))?.state,
      PublishOperationState.reconciliationRequired,
    );
    expect(meta.createBodies, hasLength(1));
  });
}
