import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/ai/ai_models.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';

import 'publish_mp4_fixture.dart';

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_platform_int_test_');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmp.path);
    engine = EngineController(
      initialWidth: 320,
      initialHeight: 180,
      cacheBudgetMb: 32,
    );
  });

  tearDown(() async {
    engine.dispose();
    cache.dispose();
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<File> createSyntheticMp4File(
    String name, {required int payloadBytes, required String resolution}
  ) async {
    final file = File('${tmp.path}${Platform.pathSeparator}$name');
    await createPublishMp4(file, resolution: resolution, minimumPayload: payloadBytes);
    return file;
  }

  test(
      'Level 1 (OAuth & PKCE): Generates valid RFC 7636 S256 challenge, rejects 401/403/429 without faking connection, refreshes tokens, and revokes on disconnect',
      () async {
    final pkce = OAuthPkcePair.generate();
    expect(pkce.codeVerifier.length, 64);
    expect(pkce.codeChallenge.isNotEmpty, isTrue);
    expect(pkce.codeChallenge, isNot(equals(pkce.codeVerifier)));
    expect(pkce.codeChallenge.contains('='), isFalse);

    var twitchRevoked = false;
    var youtubeRevoked = false;
    var tiktokRevoked = false;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((HttpRequest req) async {
      final path = req.uri.path;
      final auth = req.headers.value('authorization') ?? '';

      if (path == '/twitch/validate') {
        if (auth.contains('bad_token')) {
          req.response.statusCode = 401;
          req.response.write(jsonEncode({'status': 401, 'message': 'invalid access token'}));
        } else if (auth.contains('rate_limited')) {
          req.response.statusCode = 429;
          req.response.headers.set('retry-after', '30');
          req.response.write(jsonEncode({'status': 429, 'message': 'too many requests'}));
        } else {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'client_id': 'tw_client_1',
            'login': 'vexumi_streamer',
            'user_id': 'tw_9001',
            'scopes': ['user:read:broadcast', 'channel:manage:videos'],
            'expires_in': 3600,
          }));
        }
        await req.response.close();
      } else if (path == '/twitch/helix/users') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': [
            {
              'id': 'tw_9001',
              'login': 'vexumi_streamer',
              'display_name': 'VexumiStreamer',
            },
          ],
        }));
        await req.response.close();
      } else if (path == '/twitch/helix/videos') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': [
            {
              'id': 'vod_101',
              'user_id': 'tw_9001',
              'title': 'Evening Ranked Stream',
              'created_at': '2026-11-20T18:00:00Z',
              'duration': '1h20m15s',
              'view_count': 420,
              'viewable': 'public',
              'url': 'https://www.twitch.tv/videos/101',
            },
            {
              'id': 'vod_private_other',
              'user_id': 'other_user',
              'title': 'Private Restricted VOD',
              'created_at': '2026-11-20T19:00:00Z',
              'duration': '30m00s',
              'view_count': 5,
              'viewable': 'private',
            },
          ],
        }));
        await req.response.close();
      } else if (path == '/twitch/token') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'access_token': 'tw_refreshed_access_token',
          'refresh_token': 'tw_refreshed_refresh_token',
          'expires_in': 7200,
          'scope': ['user:read:broadcast', 'channel:manage:videos'],
        }));
        await req.response.close();
      } else if (path == '/twitch/revoke') {
        twitchRevoked = true;
        req.response.statusCode = 200;
        await req.response.close();
      } else if (path == '/google/revoke') {
        youtubeRevoked = true;
        req.response.statusCode = 200;
        await req.response.close();
      } else if (path == '/tiktok/revoke') {
        tiktokRevoked = true;
        req.response.statusCode = 200;
        await req.response.close();
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final base = 'http://127.0.0.1:${server.port}';
    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
        platformEndpointsProvider.overrideWithValue(
          PlatformEndpointsConfig(
            twitchValidateUrl: '$base/twitch/validate',
            twitchTokenUrl: '$base/twitch/token',
            twitchRevokeUrl: '$base/twitch/revoke',
            twitchHelixBaseUrl: '$base/twitch/helix',
            googleRevokeUrl: '$base/google/revoke',
            tiktokRevokeUrl: '$base/tiktok/revoke',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(platformIntegrationsProvider.notifier);

    // 1. Attempt connection with an invalid 401 token -> must stay connected: false!
    await notifier.connectTwitchOAuth(
      clientId: 'tw_client_1',
      oauthAccessToken: 'bad_token',
      isRu: true,
    );
    expect(container.read(platformIntegrationsProvider).twitch.connected, isFalse);
    expect(container.read(platformIntegrationsProvider).errorBanner,
        contains('401'));

    // 2. Attempt connection when rate-limited (429) -> must stay connected: false!
    await notifier.connectTwitchOAuth(
      clientId: 'tw_client_1',
      oauthAccessToken: 'rate_limited',
      isRu: true,
    );
    expect(container.read(platformIntegrationsProvider).twitch.connected, isFalse);
    expect(container.read(platformIntegrationsProvider).errorBanner,
        contains('429'));

    // 3. Connect with valid token + refresh token -> verified against /validate and /helix/users
    await notifier.connectTwitchOAuth(
      clientId: 'tw_client_1',
      oauthAccessToken: 'valid_tw_token',
      refreshToken: 'tw_refresh_1',
      isRu: true,
    );
    final twStatus = container.read(platformIntegrationsProvider).twitch;
    expect(twStatus.connected, isTrue);
    expect(twStatus.username, 'VexumiStreamer');
    expect(twStatus.userId, 'tw_9001');
    expect(twStatus.hasRefreshToken, isTrue);

    // 4. Verify VOD list fetched and private foreign VOD filtered out
    final vods = container.read(platformIntegrationsProvider).twitchVods;
    expect(vods.length, 1);
    expect(vods.first.id, 'vod_101');
    expect(vods.first.title, 'Evening Ranked Stream');

    // 5. Verify official Twitch download restriction notice when trying to
    //    analyze a remote VOD metadata item without a local file
    final proposals = await notifier.generateClipsFromStream(
      vod: vods.first,
      config: const AutoClipConfig(),
      isRu: true,
    );
    expect(proposals, isEmpty);
    expect(
      container.read(platformIntegrationsProvider).errorBanner,
      contains('Twitch Helix API'),
    );

    // 6. Test refresh token flow
    final refreshed =
        await notifier.refreshPlatformToken(ContentPlatform.twitch);
    expect(refreshed, isTrue);

    // 7. Test revocation on disconnect
    await notifier.disconnectPlatform(ContentPlatform.twitch);
    expect(twitchRevoked, isTrue);
    expect(container.read(platformIntegrationsProvider).twitch.connected, isFalse);
    expect(youtubeRevoked, isFalse);
    expect(tiktokRevoked, isFalse);
  });

  test(
      'Level 1 (YouTube Resumable Upload & Requirements 5, 7, 8, 9): Preserves horizontal resolution unless reframed, verifies MP4 before upload, handles mid-upload 503 failure, and resumes existing session without duplicate videos',
      () async {
    var initSessionCallCount = 0;
    var committedBytes = 0;
    var failNextChunkWith503 = true;

    late HttpServer server;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final base = 'http://127.0.0.1:${server.port}';

    server.listen((HttpRequest req) async {
      final path = req.uri.path;
      if (path == '/youtube/v3/channels') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'items': [
            {
              'id': 'UC_vexumi_test',
              'snippet': {'title': 'Vexumi Official Channel'},
            },
          ],
        }));
        await req.response.close();
      } else if (path == '/upload/youtube/v3/videos') {
        initSessionCallCount++;
        req.response.statusCode = 200;
        req.response.headers
            .set('location', '$base/upload/session/yt_sess_001');
        await req.response.close();
      } else if (path == '/upload/session/yt_sess_001') {
        final contentRange = req.headers.value('content-range') ?? '';
        final bodyBytes = await req.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );

        // Status probe: `Content-Range: bytes */<total>`
        if (contentRange.startsWith('bytes */')) {
          if (committedBytes > 0) {
            req.response.statusCode = 308;
            req.response.headers
                .set('range', 'bytes=0-${committedBytes - 1}');
          } else {
            req.response.statusCode = 308;
          }
          await req.response.close();
          return;
        }

        // Simulate transient network/server 503 after first chunk on attempt 1
        final m =
            RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(contentRange);
        final startByte = int.parse(m!.group(1)!);
        final endByte = int.parse(m.group(2)!);
        final totalBytes = int.parse(m.group(3)!);

        if (startByte > 0 && failNextChunkWith503) {
          failNextChunkWith503 = false;
          req.response.statusCode = 503;
          req.response.write('Backend temporarily unavailable');
          await req.response.close();
          return;
        }

        committedBytes = endByte + 1;
        expect(bodyBytes.length, endByte - startByte + 1);

        if (committedBytes < totalBytes) {
          req.response.statusCode = 308;
          req.response.headers
              .set('range', 'bytes=0-${committedBytes - 1}');
          await req.response.close();
        } else {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'id': 'yt_verified_video_777',
            'status': {'uploadStatus': 'uploaded', 'privacyStatus': 'private'},
          }));
          await req.response.close();
        }
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
        platformEndpointsProvider.overrideWithValue(
          PlatformEndpointsConfig(
            youtubeApiBaseUrl: '$base/youtube/v3',
            youtubeResumableUploadUrl: '$base/upload/youtube/v3/videos',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    // Prepare a 1920x1080 horizontal project with 1 clip
    final projNotifier = container.read(projectProvider.notifier);
    projNotifier.newProject(name: 'Horizontal Gaming Project');
    final mp4File =
        await createSyntheticMp4File('rendered_horizontal.mp4', payloadBytes: 600 * 1024, resolution: '1920x1080');

    final asset = MediaAsset(
      id: 'a1',
      name: 'rendered_horizontal.mp4',
      filePath: mp4File.path,
      type: MediaAssetType.video,
      durationUs: 25000000,
      width: 1920,
      height: 1080,
      hasVideo: true,
      hasAudio: true,
    );
    final baseProj = container.read(projectProvider).project;
    final vTrack = baseProj.tracks.firstWhere((t) => t.kind.name == 'video');
    projNotifier.applyProjectReplacement(
      baseProj.copyWith(
        width: 1920,
        height: 1080,
        assets: [asset],
        clips: [
          TimelineClip(
            id: 'c1',
            trackId: vTrack.id,
            kind: ClipKind.video,
            name: 'Clip 1',
            assetId: asset.id,
            timelineStartUs: 0,
            durationUs: 25000000,
            sourceInUs: 0,
            maxSourceDurationUs: 25000000,
          ),
        ],
      ),
      label: 'Setup project',
    );

    final notifier = container.read(platformIntegrationsProvider.notifier);

    // Connect YouTube account (verified against /youtube/v3/channels)
    await notifier.connectYouTubeOAuth(
      clientId: 'google_client_id_1',
      oauthAccessToken: 'ya29.valid_youtube_token',
      isRu: true,
    );
    final ytStatus = container.read(platformIntegrationsProvider).youtube;
    expect(ytStatus.connected, isTrue);
    expect(ytStatus.username, 'Vexumi Official Channel');

    // Stage 1: Prepare and verify MP4 export (targeting youtubeShorts on a 1920x1080 project)
    final draft = PublishMetadataDraft(
      title: 'Epic Clutch Moment',
      madeForKids: false,
      containsSyntheticMedia: false,
      description: 'Recorded in Vexumi Studio',
      hashtags: const ['#shorts', '#gaming'],
      destination: PublishDestination.youtubeShorts,
      youtubePrivacy: YouTubePrivacyStatus.privateVideo,
      localOutputPath: mp4File.path,
    );

    final verified = await notifier.prepareAndVerifyExportForPublish(
      draft: draft,
      isRu: true,
    );
    expect(verified, isNotNull);
    expect(verified!.isValid, isTrue);
    // Requirement 8: Must NOT silently change 1920x1080 horizontal project to 1080x1920!
    expect(verified.width, 1920);
    expect(verified.height, 1080);
    expect(verified.fileSizeBytes, mp4File.lengthSync());
    // Requirement 7: No upload has been initiated yet before user confirmation!
    expect(initSessionCallCount, 0);

    // Stage 2 (Attempt 1): User confirms upload -> chunk 1 succeeds (256 KB), chunk 2 hits 503
    final attempt1 = await notifier.confirmAndUploadVerifiedExport(isRu: true);
    expect(attempt1.success, isFalse);
    expect(initSessionCallCount, 1);
    expect(committedBytes, 256 * 1024);
    expect(container.read(platformIntegrationsProvider).canRetryLastUpload, isTrue);
    expect(
      container.read(platformIntegrationsProvider).activeResumableSessionUri,
      '$base/upload/session/yt_sess_001',
    );

    // Stage 2 (Attempt 2 - Safe Retry): Must query offset on the SAME session URI
    // (initSessionCallCount stays 1 -> zero duplicate videos!) and finish remaining chunks
    final attempt2 = await notifier.retryLastUpload(isRu: true);
    expect(attempt2.success, isTrue);
    expect(initSessionCallCount, 1); // No duplicate session created!
    expect(attempt2.remoteVideoId, 'yt_verified_video_777');
    expect(attempt2.remoteUrl, 'https://youtu.be/yt_verified_video_777');
    expect(
      container.read(platformIntegrationsProvider).publishStatusMessage,
      contains('yt_verified_video_777'),
    );
  });

  test(
      'Level 1 (TikTok Content Posting API v2 & Requirement 6): Verifies account, queries creator_info, enforces SELF_ONLY for unaudited apps, uploads MP4, and surfaces platform errors',
      () async {
    String? postedPrivacyLevel;
    var receivedBinaryBytes = 0;
    var simulateAuditError = false;

    late HttpServer server;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';

    server.listen((HttpRequest req) async {
      final path = req.uri.path;
      if (path == '/v2/user/info/') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': {
            'user': {
              'open_id': 'tt_open_123',
              'union_id': 'tt_union_123',
              'display_name': 'VexumiTikTokCreator',
            },
          },
          'error': {'code': 'ok', 'message': ''},
        }));
        await req.response.close();
      } else if (path == '/v2/post/publish/creator_info/query/') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': {
            'creator_nickname': 'VexumiTikTokCreator',
            'creator_username': 'fixture_creator',
            'privacy_level_options': ['SELF_ONLY'],
            'max_video_post_duration_sec': 600,
          },
          'error': {'code': 'ok', 'message': ''},
        }));
        await req.response.close();
      } else if (path == '/v2/post/publish/video/init/') {
        final bodyText = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(bodyText) as Map<String, dynamic>;
        final postInfo = decoded['post_info'] as Map<String, dynamic>;
        postedPrivacyLevel = postInfo['privacy_level']?.toString();

        req.response.headers.contentType = ContentType.json;
        if (simulateAuditError) {
          req.response.write(jsonEncode({
            'error': {
              'code': 'unaudited_client_can_only_post_to_private_accounts',
              'message':
                  'Unaudited application can only post to private accounts.',
            },
          }));
        } else {
          req.response.write(jsonEncode({
            'data': {
              'publish_id': 'v_pub_tt_998877',
              'upload_url': '$base/tiktok_upload/v_pub_tt_998877',
            },
            'error': {'code': 'ok', 'message': ''},
          }));
        }
        await req.response.close();
      } else if (path == '/tiktok_upload/v_pub_tt_998877') {
        final bytes = await req.fold<List<int>>(
          <int>[],
          (acc, c) => acc..addAll(c),
        );
        receivedBinaryBytes = bytes.length;
        req.response.statusCode = 201;
        await req.response.close();
      } else if (path == '/v2/post/publish/status/fetch/') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'data': {'status': 'PUBLISH_COMPLETE'},
          'error': {'code': 'ok', 'message': ''},
        }));
        await req.response.close();
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
        platformEndpointsProvider.overrideWithValue(
          PlatformEndpointsConfig(
            tiktokApiBaseUrl: '$base/v2',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    // Setup vertical 1080x1920 project
    final projNotifier = container.read(projectProvider.notifier);
    projNotifier.newProject(name: 'Vertical TikTok Clip');
    final mp4File =
        await createSyntheticMp4File('vertical_tiktok.mp4', payloadBytes: 64 * 1024, resolution: '1080x1920');

    final baseProj = container.read(projectProvider).project;
    final vTrack = baseProj.tracks.firstWhere((t) => t.kind.name == 'video');
    projNotifier.applyProjectReplacement(
      baseProj.copyWith(
        width: 1080,
        height: 1920,
        clips: [
          TimelineClip(
            id: 'c_tt',
            trackId: vTrack.id,
            kind: ClipKind.video,
            name: 'TikTok Clip',
            assetId: 'a_tt',
            timelineStartUs: 0,
            durationUs: 15000000,
            sourceInUs: 0,
            maxSourceDurationUs: 15000000,
          ),
        ],
      ),
      label: 'Setup vertical project',
    );

    final notifier = container.read(platformIntegrationsProvider.notifier);
    await notifier.connectTikTokOAuth(
      clientKey: 'aw_tiktok_key_1',
      oauthAccessToken: 'act.valid_tiktok_token',
      isRu: true,
    );
    expect(
        container.read(platformIntegrationsProvider).tiktok.connected, isTrue);
    expect(container.read(platformIntegrationsProvider).tiktok.username,
        'VexumiTikTokCreator');

    final draft = PublishMetadataDraft(
      title: 'Vertical Stream Highlight',
      tiktokOptions: const TikTokPostOptions(
        creator: TikTokCreatorInfo(username: 'fixture_creator', nickname: 'VexumiTikTokCreator',
          privacyOptions: ['SELF_ONLY'], maxDurationSeconds: 600, commentDisabled: false,
          duetDisabled: false, stitchDisabled: false), privacy: 'SELF_ONLY', consent: true,
      ),
      description: 'TikTok Clip',
      hashtags: const ['#fyp', '#gaming'],
      destination: PublishDestination.tiktok,
      localOutputPath: mp4File.path,
    );

    final verified = await notifier.prepareAndVerifyExportForPublish(
      draft: draft,
      isRu: true,
    );
    expect(verified, isNotNull);
    expect(verified!.isValid, isTrue);

    // 1. Test real TikTok platform error surfacing
    simulateAuditError = true;
    final failedRes =
        await notifier.confirmAndUploadVerifiedExport(isRu: true);
    expect(failedRes.success, isFalse);
    expect(
      failedRes.errorMessage,
      contains('unaudited_client_can_only_post_to_private_accounts'),
    );

    // 2. Test successful TikTok Content Posting API v2 upload
    simulateAuditError = false;
    final okRes = await notifier.confirmAndUploadVerifiedExport(isRu: true);
    expect(okRes.success, isTrue);
    expect(postedPrivacyLevel, 'SELF_ONLY');
    expect(receivedBinaryBytes, mp4File.lengthSync());
    expect(okRes.tiktokPublishId, 'v_pub_tt_998877');
  });

  test(
      'Level 2 (Opt-in Live Integration Check): Runs only when user provides live tokens and consent; otherwise reports Unverified without uploading',
      () async {
    final liveConsent =
        Platform.environment['VEXUMI_LIVE_TEST_CONSENT'] == 'true';
    final liveTwitchClientId =
        Platform.environment['VEXUMI_LIVE_TWITCH_CLIENT_ID'] ?? '';
    final liveTwitchToken =
        Platform.environment['VEXUMI_LIVE_TWITCH_TOKEN'] ?? '';

    final container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    addTearDown(container.dispose);

    final state = container.read(platformIntegrationsProvider);
    if (!liveConsent ||
        liveTwitchClientId.isEmpty ||
        liveTwitchToken.isEmpty) {
      // Requirement 12: When real keys and accounts are unavailable, status
      // must remain unverified/disconnected.
      expect(state.twitch.connected, isFalse);
      expect(state.youtube.connected, isFalse);
      expect(state.tiktok.connected, isFalse);
      return;
    }

    // If user explicitly provided live credentials + consent, verify read-only
    // account connection (never uploading a test video without confirmation).
    await container
        .read(platformIntegrationsProvider.notifier)
        .connectTwitchOAuth(
          clientId: liveTwitchClientId,
          oauthAccessToken: liveTwitchToken,
          isRu: true,
        );
    expect(
      container.read(platformIntegrationsProvider).twitch.clientIdConfigured,
      isTrue,
    );
  });
}
