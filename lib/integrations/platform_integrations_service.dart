import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/ai_models.dart';
import '../ai/secure_credentials_service.dart';
import '../ai/vexumi_ai_service.dart';
import '../core/time/rational_time.dart';
import '../domain/models/clip.dart';
import '../data/sqlite_cache_service.dart';
import '../domain/models/effects.dart';
import '../domain/models/media_asset.dart';
import '../domain/models/project.dart';
import '../domain/models/track.dart';
import '../state/app_services_provider.dart';
import '../state/export_provider.dart';
import '../state/project_provider.dart';
import '../state/settings_provider.dart';
import 'instagram_oauth.dart';
import 'oauth_pkce_helper.dart';
import 'platform_upload_clients.dart';
import 'publish_models.dart';
import 'verified_publish_media.dart';
import 'publish_platform_adapter.dart';
import 'publish_queue_models.dart';
import 'publish_transfer.dart';
import 'tiktok_oauth_broker.dart';

export 'oauth_pkce_helper.dart';
export 'instagram_oauth.dart' show InstagramAuthorization;
export 'platform_upload_clients.dart';
export 'publish_models.dart';
export 'publish_queue_models.dart';
export 'publish_transfer.dart';

part 'publish_operations.dart';

final platformOAuthBrowserProvider = Provider<Future<void> Function(Uri)>((ref) => (uri) async {
  if (Platform.isWindows) {
    await Process.start('rundll32.exe', ['url.dll,FileProtocolHandler', uri.toString()]);
  } else if (Platform.isMacOS) {
    await Process.start('open', [uri.toString()]);
  } else if (Platform.isLinux) {
    await Process.start('xdg-open', [uri.toString()]);
  }
});

final tiktokOAuthBrokerUriProvider = Provider<Uri?>((ref) {
  const configured = String.fromEnvironment('VEXUMI_TIKTOK_OAUTH_BROKER');
  final uri = Uri.tryParse(configured);
  return uri != null && HttpTikTokOAuthBroker.accepts(uri) ? uri : null;
});

final platformEndpointsProvider = Provider<PlatformEndpointsConfig>((ref) {
  return const PlatformEndpointsConfig();
});

final instagramOAuthBrokerUriProvider = Provider<Uri?>((ref) {
  const configured = String.fromEnvironment('VEXUMI_INSTAGRAM_OAUTH_BROKER');
  final uri = Uri.tryParse(configured);
  return uri != null && InstagramOAuth.accepts(uri) ? uri : null;
});

final instagramOAuthProvider = Provider<InstagramOAuth>((ref) => InstagramOAuth(
  ref.watch(instagramOAuthBrokerUriProvider),
  ref.watch(secureCredentialsProvider),
  ref.watch(platformOAuthBrowserProvider),
));

enum ContentPlatform {
  twitch,
  youtube,
  tiktok,
  instagram,
}

class PlatformAccountStatus {
  const PlatformAccountStatus({
    required this.platform,
    this.connected = false,
    this.username,
    this.userId,
    this.channelUrl,
    this.clientIdConfigured = false,
    this.statusMessage,
    this.scopes = const [],
    this.expiresAtIso,
    this.lastVerifiedAtIso,
    this.hasRefreshToken = false,
  });

  final ContentPlatform platform;
  final bool connected;
  final String? username;
  final String? userId;
  final String? channelUrl;
  final bool clientIdConfigured;
  final String? statusMessage;
  final List<String> scopes;
  final String? expiresAtIso;
  final String? lastVerifiedAtIso;
  final bool hasRefreshToken;

  bool get isTokenExpired {
    if (expiresAtIso == null || expiresAtIso!.isEmpty) return false;
    final dt = DateTime.tryParse(expiresAtIso!);
    if (dt == null) return false;
    return DateTime.now().toUtc().isAfter(dt);
  }

  PlatformAccountStatus copyWith({
    bool? connected,
    String? username,
    String? userId,
    String? channelUrl,
    bool? clientIdConfigured,
    String? statusMessage,
    bool clearStatus = false,
    List<String>? scopes,
    String? expiresAtIso,
    String? lastVerifiedAtIso,
    bool? hasRefreshToken,
  }) {
    return PlatformAccountStatus(
      platform: platform,
      connected: connected ?? this.connected,
      username: username ?? this.username,
      userId: userId ?? this.userId,
      channelUrl: channelUrl ?? this.channelUrl,
      clientIdConfigured: clientIdConfigured ?? this.clientIdConfigured,
      statusMessage: clearStatus ? null : (statusMessage ?? this.statusMessage),
      scopes: scopes ?? this.scopes,
      expiresAtIso: expiresAtIso ?? this.expiresAtIso,
      lastVerifiedAtIso: lastVerifiedAtIso ?? this.lastVerifiedAtIso,
      hasRefreshToken: hasRefreshToken ?? this.hasRefreshToken,
    );
  }
}

class TwitchVodItem {
  const TwitchVodItem({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.durationUs,
    required this.viewCount,
    this.thumbnailPath,
    this.localFilePath,
    this.streamUrl,
    this.gameName = 'Just Chatting / Gaming',
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final int durationUs;
  final int viewCount;
  final String? thumbnailPath;
  final String? localFilePath;
  final String? streamUrl;
  final String gameName;

  String get formattedDuration => formatTimecode(durationUs, FrameRate.fps30);
}

enum ProposalStatus {
  pending,
  accepted,
  rejected,
}

class StreamClipProposal {
  const StreamClipProposal({
    required this.id,
    required this.sourceVodId,
    required this.sourceFilePath,
    required this.title,
    required this.startUs,
    required this.endUs,
    required this.reason,
    required this.confidence,
    required this.aspectRatio,
    this.thumbnailPath,
    this.status = ProposalStatus.pending,
    this.createdProjectPath,
  });

  final String id;
  final String sourceVodId;
  final String sourceFilePath;
  final String title;
  final int startUs;
  final int endUs;
  final String reason;
  final double confidence;
  final TargetAspectPreset aspectRatio;
  final String? thumbnailPath;
  final ProposalStatus status;
  final String? createdProjectPath;

  int get durationUs => math.max(0, endUs - startUs);

  String get timecodeRangeLabel =>
      '${formatTimecode(startUs, FrameRate.fps30)} – ${formatTimecode(endUs, FrameRate.fps30)}';

  StreamClipProposal copyWith({
    String? title,
    int? startUs,
    int? endUs,
    String? reason,
    double? confidence,
    TargetAspectPreset? aspectRatio,
    String? thumbnailPath,
    ProposalStatus? status,
    String? createdProjectPath,
  }) {
    return StreamClipProposal(
      id: id,
      sourceVodId: sourceVodId,
      sourceFilePath: sourceFilePath,
      title: title ?? this.title,
      startUs: startUs ?? this.startUs,
      endUs: endUs ?? this.endUs,
      reason: reason ?? this.reason,
      confidence: confidence ?? this.confidence,
      aspectRatio: aspectRatio ?? this.aspectRatio,
      thumbnailPath: thumbnailPath ?? this.thumbnailPath,
      status: status ?? this.status,
      createdProjectPath: createdProjectPath ?? this.createdProjectPath,
    );
  }
}

enum YouTubePrivacyStatus {
  privateVideo,
  unlisted,
  publicVideo,
}

class PublishMetadataDraft {
  const PublishMetadataDraft({
    required this.title,
    required this.description,
    required this.hashtags,
    this.tags,
    this.language,
    this.madeForKids,
    this.containsSyntheticMedia,
    this.coverPath,
    this.tiktokOptions,
    this.destination = PublishDestination.youtubeShorts,
    this.youtubePrivacy = YouTubePrivacyStatus.privateVideo,
    this.category = 'Gaming',
    this.localOutputPath,
    this.publishAt,
  });

  final String title;
  final String description;
  final List<String> hashtags;
  final List<String>? tags;
  final String? language;
  final bool? madeForKids;
  final bool? containsSyntheticMedia;
  final String? coverPath;
  final TikTokPostOptions? tiktokOptions;
  final PublishDestination destination;
  final YouTubePrivacyStatus youtubePrivacy;
  final String category;
  final String? localOutputPath;

  /// YouTube server-side publish time. Requires a private, unpublished video.
  final DateTime? publishAt;

  PublishMetadataDraft copyWith({
    String? title,
    String? description,
    List<String>? hashtags,
    PublishDestination? destination,
    YouTubePrivacyStatus? youtubePrivacy,
    String? category,
    String? localOutputPath,
    DateTime? publishAt,
  }) {
    return PublishMetadataDraft(
      title: title ?? this.title,
      description: description ?? this.description,
      hashtags: hashtags ?? this.hashtags,
      tags: tags,
      language: language,
      madeForKids: madeForKids,
      containsSyntheticMedia: containsSyntheticMedia,
      coverPath: coverPath,
      tiktokOptions: tiktokOptions,
      destination: destination ?? this.destination,
      youtubePrivacy: youtubePrivacy ?? this.youtubePrivacy,
      category: category ?? this.category,
      localOutputPath: localOutputPath ?? this.localOutputPath,
      publishAt: publishAt ?? this.publishAt,
    );
  }
}

/// Outgoing metadata for [destination]. With [saved] (a confirmed attempt or
/// queued job snapshot) the confirmed values are used instead of the draft.
PublishMetadataDraft publishMetadataDraftFor(
  PublishDestination destination,
  PublishMetadata metadata, {
  Map<String, Object?>? saved,
  bool? kids,
  bool? synthetic,
}) {
  String value(PublishField field) => saved == null
      ? metadata.value(field, destination)
      : saved[field.name] as String? ?? '';
  final title = value(PublishField.title);
  final description = value(PublishField.description);
  return PublishMetadataDraft(
    title: saved == null && destination == PublishDestination.tiktok
        ? publishCaption(title, [description])
        : title,
    description: description,
    hashtags: saved == null
        ? normalizePublishHashtags(value(PublishField.hashtags))
        : (saved['hashtags'] as List).cast<String>(),
    tags: saved == null
        ? value(PublishField.tags)
              .split(',')
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList()
        : (saved['tags'] as List? ?? const []).cast<String>(),
    language: value(PublishField.language).trim(),
    destination: destination,
    youtubePrivacy:
        YouTubePrivacyStatus.values.asNameMap()[saved?['privacy'] ??
            value(PublishField.visibility)] ??
        YouTubePrivacyStatus.privateVideo,
    category: value(PublishField.category),
    coverPath: value(PublishField.cover),
    madeForKids: kids ?? saved?['madeForKids'] as bool?,
    containsSyntheticMedia:
        synthetic ?? saved?['containsSyntheticMedia'] as bool?,
    publishAt: DateTime.tryParse(saved?['publishAt'] as String? ?? '')?.toUtc(),
  );
}

/// The confirmed snapshot stored on an attempt or queued job.
Map<String, Object?> publishConfirmedMetadata({
  required PublishDestination destination,
  required PublishMetadata draftMetadata,
  required PublishMetadataDraft metadata,
  TikTokPostOptions? tiktok,
  InstagramReelsOptions? instagram,
}) => Map.unmodifiable(
  destination == PublishDestination.instagramReels
      ? {
          'description': draftMetadata.value(
            PublishField.description,
            destination,
          ),
          'hashtags': List<String>.unmodifiable(
            normalizePublishHashtags(
              draftMetadata.value(PublishField.hashtags, destination),
            ),
          ),
          'thumbnailOffsetMs': instagram?.thumbnailOffsetMs,
          'isAiGenerated': instagram?.isAiGenerated,
        }
      : {
          'title': metadata.title,
          'description': metadata.description,
          'hashtags': List<String>.unmodifiable(metadata.hashtags),
          'tags': List<String>.unmodifiable(metadata.tags ?? []),
          'privacy': metadata.youtubePrivacy.name,
          'category': metadata.category,
          'language': metadata.language,
          'cover': metadata.coverPath,
          'madeForKids': metadata.madeForKids,
          'containsSyntheticMedia': metadata.containsSyntheticMedia,
          if (metadata.publishAt case final at?)
            'publishAt': at.toUtc().toIso8601String(),
          if (tiktok != null) ...{
            'tiktokPrivacy': tiktok.privacy,
            'creatorUsername': tiktok.creator.username,
            'creatorNickname': tiktok.creator.nickname,
            'comments': tiktok.comments,
            'duet': tiktok.duet,
            'stitch': tiktok.stitch,
            'ownBrand': tiktok.ownBrand,
            'brandedContent': tiktok.brandedContent,
            'consent': tiktok.consent,
          },
        },
);

class PublishFormatCheckResult {
  const PublishFormatCheckResult({
    required this.isValid,
    required this.warnings,
    required this.errors,
  });

  final bool isValid;
  final List<String> warnings;
  final List<String> errors;
}

class PlatformIntegrationsState {
  const PlatformIntegrationsState({
    this.twitch = const PlatformAccountStatus(platform: ContentPlatform.twitch),
    this.youtube =
        const PlatformAccountStatus(platform: ContentPlatform.youtube),
    this.tiktok = const PlatformAccountStatus(platform: ContentPlatform.tiktok),
    this.twitchVods = const [],
    this.clipProposals = const [],
    this.isAnalyzingStream = false,
    this.streamAnalysisProgress = 0.0,
    this.isPublishing = false,
    this.publishProgress = 0.0,
    this.publishStatusMessage,
    this.lastPublishedFilePath,
    this.verifiedExportArtifact,
    this.pendingUploadDraft,
    this.activeResumableSessionUri,
    this.activeTikTokPublishId,
    this.lastUploadResult,
    this.canRetryLastUpload = false,
    this.errorBanner,
  });

  final PlatformAccountStatus twitch;
  final PlatformAccountStatus youtube;
  final PlatformAccountStatus tiktok;
  final List<TwitchVodItem> twitchVods;
  final List<StreamClipProposal> clipProposals;
  final bool isAnalyzingStream;
  final double streamAnalysisProgress;
  final bool isPublishing;
  final double publishProgress;
  final String? publishStatusMessage;
  final String? lastPublishedFilePath;
  final VerifiedExportArtifact? verifiedExportArtifact;
  final PublishMetadataDraft? pendingUploadDraft;
  final String? activeResumableSessionUri;
  final String? activeTikTokPublishId;
  final PlatformUploadResult? lastUploadResult;
  final bool canRetryLastUpload;
  final String? errorBanner;

  PlatformIntegrationsState copyWith({
    PlatformAccountStatus? twitch,
    PlatformAccountStatus? youtube,
    PlatformAccountStatus? tiktok,
    List<TwitchVodItem>? twitchVods,
    List<StreamClipProposal>? clipProposals,
    bool? isAnalyzingStream,
    double? streamAnalysisProgress,
    bool? isPublishing,
    double? publishProgress,
    String? publishStatusMessage,
    bool clearPublishStatus = false,
    String? lastPublishedFilePath,
    VerifiedExportArtifact? verifiedExportArtifact,
    bool clearVerifiedArtifact = false,
    PublishMetadataDraft? pendingUploadDraft,
    bool clearPendingDraft = false,
    String? activeResumableSessionUri,
    bool clearResumableSession = false,
    String? activeTikTokPublishId,
    bool clearTikTokPublishId = false,
    PlatformUploadResult? lastUploadResult,
    bool? canRetryLastUpload,
    String? errorBanner,
    bool clearError = false,
  }) {
    return PlatformIntegrationsState(
      twitch: twitch ?? this.twitch,
      youtube: youtube ?? this.youtube,
      tiktok: tiktok ?? this.tiktok,
      twitchVods: twitchVods ?? this.twitchVods,
      clipProposals: clipProposals ?? this.clipProposals,
      isAnalyzingStream: isAnalyzingStream ?? this.isAnalyzingStream,
      streamAnalysisProgress:
          streamAnalysisProgress ?? this.streamAnalysisProgress,
      isPublishing: isPublishing ?? this.isPublishing,
      publishProgress: publishProgress ?? this.publishProgress,
      publishStatusMessage: clearPublishStatus
          ? null
          : (publishStatusMessage ?? this.publishStatusMessage),
      lastPublishedFilePath:
          lastPublishedFilePath ?? this.lastPublishedFilePath,
      verifiedExportArtifact: clearVerifiedArtifact
          ? null
          : (verifiedExportArtifact ?? this.verifiedExportArtifact),
      pendingUploadDraft: clearPendingDraft
          ? null
          : (pendingUploadDraft ?? this.pendingUploadDraft),
      activeResumableSessionUri: clearResumableSession
          ? null
          : (activeResumableSessionUri ?? this.activeResumableSessionUri),
      activeTikTokPublishId: clearTikTokPublishId
          ? null
          : (activeTikTokPublishId ?? this.activeTikTokPublishId),
      lastUploadResult: lastUploadResult ?? this.lastUploadResult,
      canRetryLastUpload: canRetryLastUpload ?? this.canRetryLastUpload,
      errorBanner: clearError ? null : (errorBanner ?? this.errorBanner),
    );
  }
}

final platformIntegrationsProvider = NotifierProvider<
    PlatformIntegrationsNotifier, PlatformIntegrationsState>(
  PlatformIntegrationsNotifier.new,
);

class PlatformIntegrationsNotifier extends Notifier<PlatformIntegrationsState> {
  static const _kTwitchClientId = 'twitch.client_id';
  static const _kTwitchClientSecret = 'twitch.client_secret';
  static const _kTwitchAccessToken = 'twitch.access_token';
  static const _kTwitchRefreshToken = 'twitch.refresh_token';
  static const _kTwitchExpiresAt = 'twitch.expires_at';
  static const _kTwitchUsername = 'twitch.username';
  static const _kTwitchUserId = 'twitch.user_id';

  static const _kYoutubeClientId = 'youtube.client_id';
  static const _kYoutubeClientSecret = 'youtube.client_secret';
  static const _kYoutubeAccessToken = 'youtube.access_token';
  static const _kYoutubeRefreshToken = 'youtube.refresh_token';
  static const _kYoutubeExpiresAt = 'youtube.expires_at';
  static const _kYoutubeChannelId = 'youtube.channel_id';
  static const _kYoutubeScopes = 'youtube.scopes';
  static const _kTiktokOpenId = 'tiktok.open_id';
  static const _kTiktokScopes = 'tiktok.scopes';
  static const _kYoutubeChannelName = 'youtube.channel_name';

  static const _kTiktokClientKey = 'tiktok.client_key';
  static const _kTiktokAccessToken = 'tiktok.access_token';
  static const _kTiktokRefreshToken = 'tiktok.refresh_token';
  static const _kTiktokExpiresAt = 'tiktok.expires_at';
  static const _kTiktokUsername = 'tiktok.username';

  AiCancellationToken? _activePublishCancelToken;
  ContentPlatform? _activePublishPlatform;
  InstagramOAuth get _instagramOAuth => ref.read(instagramOAuthProvider);
  PlatformIntegrationsState get publicationState => state;
  SqliteCacheService get publicationCache => ref.read(sqliteCacheProvider);

  void setPublicationActivity(AiCancellationToken? token, {ContentPlatform? platform}) {
    _activePublishCancelToken = token;
    _activePublishPlatform = token == null ? null : platform;
    if (ref.mounted) state = state.copyWith(isPublishing: token != null);
  }

  void stopPublicationTransfer() => _activePublishCancelToken?.cancel();

  Future<void> _credentialsLoaded = Future<void>.value();

  /// Completes once the saved accounts are in [state]. The publish scheduler
  /// can be the first reader of this provider after a start.
  Future<void> get credentialsLoaded => _credentialsLoaded;

  @override
  PlatformIntegrationsState build() {
    final loaded = Completer<void>();
    _credentialsLoaded = loaded.future;
    Future.microtask(_loadSavedCredentials).whenComplete(loaded.complete);
    return const PlatformIntegrationsState();
  }

  Future<SecureCredentialsService> _getVault() async {
    final vault = ref.read(secureCredentialsProvider);
    await vault.init(
      overrideDirectory: ref.read(sqliteCacheProvider).cacheRootPath,
    );
    return vault;
  }

  Future<OfficialPlatformApiClients> _getApiClients() async {
    final vault = await _getVault();
    return OfficialPlatformApiClients(
      endpoints: ref.read(platformEndpointsProvider),
      credentials: vault,
    );
  }

  Future<TikTokOAuthBroker?> _tiktokBroker() async {
    final uri = ref.read(tiktokOAuthBrokerUriProvider);
    return uri == null ? null : HttpTikTokOAuthBroker(uri, await _getApiClients());
  }

  Future<void> _loadSavedCredentials() async {
    final vault = await _getVault();
    if (!ref.mounted) return;
    final twClientId = vault.getSecret(_kTwitchClientId);
    final twToken = vault.getSecret(_kTwitchAccessToken);
    final twRefresh = vault.getSecret(_kTwitchRefreshToken);
    final twExpires = vault.getSecret(_kTwitchExpiresAt);
    final twUser = vault.getSecret(_kTwitchUsername);
    final twUserId = vault.getSecret(_kTwitchUserId);

    final ytClientId = vault.getSecret(_kYoutubeClientId);
    final ytToken = vault.getSecret(_kYoutubeAccessToken);
    final ytRefresh = vault.getSecret(_kYoutubeRefreshToken);
    final ytExpires = vault.getSecret(_kYoutubeExpiresAt);
    final ytChannel = vault.getSecret(_kYoutubeChannelName);

    final ttKey = vault.getSecret(_kTiktokClientKey);
    final ttToken = vault.getSecret(_kTiktokAccessToken);
    final ttRefresh = vault.getSecret(_kTiktokRefreshToken);
    final ttExpires = vault.getSecret(_kTiktokExpiresAt);
    final ttUser = vault.getSecret(_kTiktokUsername);

    state = state.copyWith(
      twitch: PlatformAccountStatus(
        platform: ContentPlatform.twitch,
        clientIdConfigured: twClientId != null && twClientId.isNotEmpty,
        connected: twToken != null && twToken.isNotEmpty,
        username: twUser,
        userId: twUserId,
        channelUrl: twUser != null ? 'https://twitch.tv/$twUser' : null,
        expiresAtIso: twExpires,
        hasRefreshToken: twRefresh != null && twRefresh.isNotEmpty,
      ),
      youtube: PlatformAccountStatus(
        platform: ContentPlatform.youtube,
        clientIdConfigured: ytClientId != null && ytClientId.isNotEmpty,
        connected: ytToken != null && ytToken.isNotEmpty,
        username: ytChannel,
        userId: vault.getSecret(_kYoutubeChannelId),
        scopes: (vault.getSecret(_kYoutubeScopes) ?? '').split(' ').where((s) => s.isNotEmpty).toList(),
        expiresAtIso: ytExpires,
        hasRefreshToken: ytRefresh != null && ytRefresh.isNotEmpty,
      ),
      tiktok: PlatformAccountStatus(
        platform: ContentPlatform.tiktok,
        clientIdConfigured: ttKey != null && ttKey.isNotEmpty && ref.read(tiktokOAuthBrokerUriProvider) != null,
        connected: ttToken != null && ttToken.isNotEmpty,
        username: ttUser,
        userId: vault.getSecret(_kTiktokOpenId),
        scopes: (vault.getSecret(_kTiktokScopes) ?? '').split(' ').where((s) => s.isNotEmpty).toList(),
        expiresAtIso: ttExpires,
        hasRefreshToken: ttRefresh != null && ttRefresh.isNotEmpty,
      ),
    );

    if (state.twitch.connected) {
      await fetchTwitchVods();
    }
  }

  void clearError() {
    state = state.copyWith(clearError: true);
  }

  Future<void> connectTwitchOAuth({
    required String clientId,
    String? clientSecret,
    String? oauthAccessToken,
    String? refreshToken,
    bool launchBrowserFlow = false,
    bool isRu = true,
  }) async {
    final cleanClientId = clientId.trim();
    if (cleanClientId.isEmpty) {
      state = state.copyWith(
        errorBanner: isRu
            ? 'Укажите Twitch Client ID из консоли разработчика Twitch.'
            : 'Please provide your Twitch Client ID from the Twitch Developer Console.',
      );
      return;
    }

    final vault = await _getVault();
    final api = await _getApiClients();
    final endpoints = ref.read(platformEndpointsProvider);
    vault.setSecret(_kTwitchClientId, cleanClientId);
    if (clientSecret != null && clientSecret.trim().isNotEmpty) {
      vault.setSecret(_kTwitchClientSecret, clientSecret.trim());
    }

    var token = oauthAccessToken?.trim() ?? '';
    var resolvedRefresh = refreshToken?.trim() ?? '';
    String? expiresAtIso;
    List<String> scopes = const [];

    if (launchBrowserFlow && token.isEmpty) {
      final pkce = OAuthPkcePair.generate();
      final savedSecret = vault.getSecret(_kTwitchClientSecret) ?? '';
      final useAuthCode = savedSecret.isNotEmpty;
      final flowRes = await _runLoopbackOAuthBrowserFlow(
        expectedState: pkce.state,
        allowImplicit: !useAuthCode,
        authorizeUrlBuilder: (redirectUri) =>
            '${endpoints.twitchAuthorizeUrl}'
            '?client_id=${Uri.encodeComponent(cleanClientId)}'
            '&redirect_uri=${Uri.encodeComponent(redirectUri)}'
            '&response_type=${useAuthCode ? "code" : "token"}'
            '&scope=${Uri.encodeComponent("user:read:broadcast channel:manage:videos clips:edit")}'
            '&state=${Uri.encodeComponent(pkce.state)}'
            '&code_challenge=${Uri.encodeComponent(pkce.codeChallenge)}'
            '&code_challenge_method=S256',
      );
      if (flowRes != null) {
        if (flowRes.error != null) {
          state = state.copyWith(errorBanner: flowRes.error);
          return;
        }
        if (flowRes.accessToken != null && flowRes.accessToken!.isNotEmpty) {
          token = flowRes.accessToken!;
        } else if (flowRes.code != null && flowRes.code!.isNotEmpty) {
          final exch = await api.exchangeAuthorizationCode(
            tokenEndpointUrl: endpoints.twitchTokenUrl,
            formFields: {
              'client_id': cleanClientId,
              if (savedSecret.isNotEmpty) 'client_secret': savedSecret,
              'code': flowRes.code!,
              'grant_type': 'authorization_code',
              'redirect_uri': flowRes.redirectUri,
              'code_verifier': pkce.codeVerifier,
            },
            platformLabel: 'Twitch OAuth',
            isRu: isRu,
          );
          if (exch.bundle == null) {
            state = state.copyWith(errorBanner: exch.error);
            return;
          }
          token = exch.bundle!.accessToken;
          resolvedRefresh = exch.bundle!.refreshToken ?? resolvedRefresh;
          expiresAtIso = exch.bundle!.expiresAtIso;
          scopes = exch.bundle!.scopes;
        }
      }
    }

    if (token.isEmpty) {
      state = state.copyWith(
        twitch: state.twitch.copyWith(
          clientIdConfigured: true,
          connected: false,
          statusMessage: isRu
              ? 'Client ID сохранён (Статус: Не проверено). Авторизуйтесь через браузер Twitch OAuth или укажите действующий токен доступа.'
              : 'Client ID saved (Status: Unverified). Authorize via Twitch OAuth browser flow or provide a valid access token.',
        ),
      );
      return;
    }

    // Real verification against Twitch /oauth2/validate and /helix/users
    final verified = await api.verifyTwitchAccount(
      clientId: cleanClientId,
      accessToken: token,
      isRu: isRu,
    );

    if (!verified.connected ||
        verified.username == null ||
        verified.userId == null) {
      state = state.copyWith(
        twitch: PlatformAccountStatus(
          platform: ContentPlatform.twitch,
          connected: false,
          clientIdConfigured: true,
          statusMessage: verified.error ??
              (isRu
                  ? 'Проверка подключения к Twitch не пройдена (Не проверено).'
                  : 'Twitch connection verification failed (Unverified).'),
        ),
        errorBanner: verified.error,
      );
      return;
    }

    vault.setSecret(_kTwitchAccessToken, token);
    if (resolvedRefresh.isNotEmpty) {
      vault.setSecret(_kTwitchRefreshToken, resolvedRefresh);
    }
    final finalExpires = verified.expiresAtIso ?? expiresAtIso;
    if (finalExpires != null) {
      vault.setSecret(_kTwitchExpiresAt, finalExpires);
    }
    vault.setSecret(_kTwitchUsername, verified.username!);
    vault.setSecret(_kTwitchUserId, verified.userId!);

    state = state.copyWith(
      twitch: PlatformAccountStatus(
        platform: ContentPlatform.twitch,
        connected: true,
        clientIdConfigured: true,
        username: verified.username,
        userId: verified.userId,
        channelUrl: 'https://twitch.tv/${verified.username}',
        scopes: verified.scopes.isNotEmpty ? verified.scopes : scopes,
        expiresAtIso: finalExpires,
        lastVerifiedAtIso: DateTime.now().toUtc().toIso8601String(),
        hasRefreshToken: resolvedRefresh.isNotEmpty,
        statusMessage: isRu
            ? 'Подключено и проверено через Twitch Helix API (${verified.username})'
            : 'Connected and verified via Twitch Helix API (${verified.username})',
      ),
      clearError: true,
    );

    await fetchTwitchVods();
  }

  /// Refreshes an expired OAuth 2.0 access token using the stored refresh token.
  Future<bool> refreshPlatformToken(
    ContentPlatform platform, {
    bool isRu = true,
  }) async {
    final vault = await _getVault();
    final api = await _getApiClients();
    final endpoints = ref.read(platformEndpointsProvider);

    switch (platform) {
      case ContentPlatform.instagram:
        final id = _instagramOAuth.account?.id;
        return id != null &&
            await _instagramOAuth.renew(id) == InstagramAuthorization.ready;
      case ContentPlatform.twitch:
        final clientId = vault.getSecret(_kTwitchClientId) ?? '';
        final clientSecret = vault.getSecret(_kTwitchClientSecret) ?? '';
        final refresh = vault.getSecret(_kTwitchRefreshToken) ?? '';
        if (clientId.isEmpty || refresh.isEmpty) return false;
        final res = await api.exchangeAuthorizationCode(
          tokenEndpointUrl: endpoints.twitchTokenUrl,
          formFields: {
            'grant_type': 'refresh_token',
            'refresh_token': refresh,
            'client_id': clientId,
            if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
          },
          platformLabel: 'Twitch OAuth Refresh',
          isRu: isRu,
        );
        if (res.bundle == null) return false;
        vault.setSecret(_kTwitchAccessToken, res.bundle!.accessToken);
        if (res.bundle!.refreshToken != null) {
          vault.setSecret(_kTwitchRefreshToken, res.bundle!.refreshToken!);
        }
        if (res.bundle!.expiresAtIso != null) {
          vault.setSecret(_kTwitchExpiresAt, res.bundle!.expiresAtIso!);
        }
        state = state.copyWith(
          twitch: state.twitch.copyWith(
            expiresAtIso: res.bundle!.expiresAtIso,
            hasRefreshToken: true,
          ),
        );
        return true;

      case ContentPlatform.youtube:
        final clientId = vault.getSecret(_kYoutubeClientId) ?? '';
        final clientSecret = vault.getSecret(_kYoutubeClientSecret) ?? '';
        final refresh = vault.getSecret(_kYoutubeRefreshToken) ?? '';
        if (clientId.isEmpty || refresh.isEmpty) return false;
        final res = await api.exchangeAuthorizationCode(
          tokenEndpointUrl: endpoints.googleTokenUrl,
          formFields: {
            'grant_type': 'refresh_token',
            'refresh_token': refresh,
            'client_id': clientId,
            if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
          },
          platformLabel: 'Google OAuth Refresh',
          isRu: isRu,
        );
        if (res.bundle == null) return false;
        vault.setSecret(_kYoutubeAccessToken, res.bundle!.accessToken);
        if (res.bundle!.refreshToken != null) {
          vault.setSecret(_kYoutubeRefreshToken, res.bundle!.refreshToken!);
        }
        if (res.bundle!.expiresAtIso != null) {
          vault.setSecret(_kYoutubeExpiresAt, res.bundle!.expiresAtIso!);
        }
        if (res.bundle!.scopes.isNotEmpty) vault.setSecret(_kYoutubeScopes, res.bundle!.scopes.join(' '));
        state = state.copyWith(
          youtube: state.youtube.copyWith(
            scopes: res.bundle!.scopes.isEmpty ? state.youtube.scopes : res.bundle!.scopes,
            expiresAtIso: res.bundle!.expiresAtIso,
            hasRefreshToken: true,
          ),
        );
        return true;

      case ContentPlatform.tiktok:
        final clientKey = vault.getSecret(_kTiktokClientKey) ?? '';
        final broker = await _tiktokBroker();
        final refresh = vault.getSecret(_kTiktokRefreshToken) ?? '';
        if (clientKey.isEmpty || refresh.isEmpty || broker == null) return false;
        final res = await broker.refresh(clientKey: clientKey, refreshToken: refresh, isRu: isRu);
        if (res.bundle == null) return false;
        vault.setSecret(_kTiktokAccessToken, res.bundle!.accessToken);
        if (res.bundle!.refreshToken != null) {
          vault.setSecret(_kTiktokRefreshToken, res.bundle!.refreshToken!);
        }
        if (res.bundle!.expiresAtIso != null) {
          vault.setSecret(_kTiktokExpiresAt, res.bundle!.expiresAtIso!);
        }
        if (res.bundle!.scopes.isNotEmpty) vault.setSecret(_kTiktokScopes, res.bundle!.scopes.join(' '));
        state = state.copyWith(
          tiktok: state.tiktok.copyWith(
            scopes: res.bundle!.scopes.isEmpty ? state.tiktok.scopes : res.bundle!.scopes,
            expiresAtIso: res.bundle!.expiresAtIso,
            hasRefreshToken: true,
          ),
        );
        return true;
    }
  }

  /// Revokes OAuth access at the provider's official revocation endpoint and
  /// wipes stored tokens from Windows DPAPI protected storage.
  Future<void> disconnectPlatform(ContentPlatform platform) async {
    final vault = await _getVault();
    final api = await _getApiClients();
    final endpoints = ref.read(platformEndpointsProvider);

    switch (platform) {
      case ContentPlatform.instagram:
        await disconnectInstagram();
        return;
      case ContentPlatform.twitch:
        final clientId = vault.getSecret(_kTwitchClientId) ?? '';
        final token = vault.getSecret(_kTwitchAccessToken) ?? '';
        if (clientId.isNotEmpty && token.isNotEmpty) {
          await api.revokeToken(
            revokeUrl: endpoints.twitchRevokeUrl,
            formFields: {'client_id': clientId, 'token': token},
          );
        }
        vault.deleteSecret(_kTwitchAccessToken);
        vault.deleteSecret(_kTwitchRefreshToken);
        vault.deleteSecret(_kTwitchExpiresAt);
        vault.deleteSecret(_kTwitchUsername);
        vault.deleteSecret(_kTwitchUserId);
        state = state.copyWith(
          twitch: const PlatformAccountStatus(platform: ContentPlatform.twitch),
          twitchVods:
              state.twitchVods.where((v) => v.localFilePath != null).toList(),
        );

      case ContentPlatform.youtube:
        final token = vault.getSecret(_kYoutubeAccessToken) ?? '';
        if (token.isNotEmpty) {
          await api.revokeToken(
            revokeUrl: endpoints.googleRevokeUrl,
            formFields: {'token': token},
          );
        }
        vault.deleteSecret(_kYoutubeAccessToken);
        vault.deleteSecret(_kYoutubeRefreshToken);
        vault.deleteSecret(_kYoutubeExpiresAt);
        vault.deleteSecret(_kYoutubeChannelName);
        vault.deleteSecret(_kYoutubeChannelId);
        vault.deleteSecret(_kYoutubeScopes);
        state = state.copyWith(
          youtube:
              const PlatformAccountStatus(platform: ContentPlatform.youtube),
        );

      case ContentPlatform.tiktok:
        final clientKey = vault.getSecret(_kTiktokClientKey) ?? '';
        final broker = await _tiktokBroker();
        final token = vault.getSecret(_kTiktokAccessToken) ?? '';
        if (clientKey.isNotEmpty && token.isNotEmpty) {
          if (broker != null) {
            await broker.revoke(clientKey: clientKey, accessToken: token);
          } else {
            await api.revokeToken(revokeUrl: endpoints.tiktokRevokeUrl,
              formFields: {'client_key': clientKey, 'token': token});
          }
        }
        vault.deleteSecret(_kTiktokAccessToken);
        vault.deleteSecret(_kTiktokRefreshToken);
        vault.deleteSecret(_kTiktokExpiresAt);
        vault.deleteSecret(_kTiktokUsername);
        vault.deleteSecret(_kTiktokOpenId);
        vault.deleteSecret(_kTiktokScopes);
        state = state.copyWith(
          tiktok: const PlatformAccountStatus(platform: ContentPlatform.tiktok),
        );
    }
  }

  Future<void> connectYouTubeOAuth({
    required String clientId,
    String? clientSecret,
    String? oauthAccessToken,
    String? refreshToken,
    String? channelName,
    bool launchBrowserFlow = false,
    bool isRu = true,
  }) async {
    final cleanClientId = clientId.trim();
    if (cleanClientId.isEmpty) {
      state = state.copyWith(
        errorBanner: isRu
            ? 'Укажите Google OAuth Client ID для YouTube Data API v3.'
            : 'Please provide your Google OAuth Client ID for YouTube Data API v3.',
      );
      return;
    }

    final vault = await _getVault();
    final api = await _getApiClients();
    final endpoints = ref.read(platformEndpointsProvider);
    vault.setSecret(_kYoutubeClientId, cleanClientId);
    if (clientSecret != null && clientSecret.trim().isNotEmpty) {
      vault.setSecret(_kYoutubeClientSecret, clientSecret.trim());
    }

    var token = oauthAccessToken?.trim() ?? '';
    var resolvedRefresh = refreshToken?.trim() ?? '';
    String? expiresAtIso;
    List<String> scopes = const [
      'https://www.googleapis.com/auth/youtube.upload',
      'https://www.googleapis.com/auth/youtube.readonly',
    ];

    if (launchBrowserFlow && token.isEmpty) {
      final pkce = OAuthPkcePair.generate();
      final savedSecret = vault.getSecret(_kYoutubeClientSecret) ?? '';
      final flowRes = await _runLoopbackOAuthBrowserFlow(
        expectedState: pkce.state,
        authorizeUrlBuilder: (redirectUri) =>
            '${endpoints.googleAuthorizeUrl}'
            '?client_id=${Uri.encodeComponent(cleanClientId)}'
            '&redirect_uri=${Uri.encodeComponent(redirectUri)}'
            '&response_type=code'
            '&access_type=offline'
            '&prompt=consent'
            '&scope=${Uri.encodeComponent(scopes.join(" "))}'
            '&state=${Uri.encodeComponent(pkce.state)}'
            '&code_challenge=${Uri.encodeComponent(pkce.codeChallenge)}'
            '&code_challenge_method=S256',
      );
      if (flowRes != null) {
        if (flowRes.error != null) {
          state = state.copyWith(errorBanner: flowRes.error);
          return;
        }
        if (flowRes.accessToken != null && flowRes.accessToken!.isNotEmpty) {
          token = flowRes.accessToken!;
        } else if (flowRes.code != null && flowRes.code!.isNotEmpty) {
          final exch = await api.exchangeAuthorizationCode(
            tokenEndpointUrl: endpoints.googleTokenUrl,
            formFields: {
              'client_id': cleanClientId,
              if (savedSecret.isNotEmpty) 'client_secret': savedSecret,
              'code': flowRes.code!,
              'grant_type': 'authorization_code',
              'redirect_uri': flowRes.redirectUri,
              'code_verifier': pkce.codeVerifier,
            },
            platformLabel: 'Google OAuth 2.0',
            isRu: isRu,
          );
          if (exch.bundle == null) {
            state = state.copyWith(errorBanner: exch.error);
            return;
          }
          token = exch.bundle!.accessToken;
          resolvedRefresh = exch.bundle!.refreshToken ?? resolvedRefresh;
          expiresAtIso = exch.bundle!.expiresAtIso;
          scopes = exch.bundle!.scopes;
        }
      }
    }

    if (token.isEmpty) {
      state = state.copyWith(
        youtube: state.youtube.copyWith(
          clientIdConfigured: true,
          connected: false,
          statusMessage: isRu
              ? 'Google Client ID сохранён (Статус: Не проверено). Авторизуйтесь через браузер OAuth 2.0 (Authorization Code + PKCE).'
              : 'Google Client ID saved (Status: Unverified). Authorize via OAuth 2.0 browser flow (Authorization Code + PKCE).',
        ),
      );
      return;
    }

    // Real verification against GET /youtube/v3/channels?part=snippet&mine=true
    final verified = await api.verifyYouTubeAccount(
      accessToken: token,
      isRu: isRu,
    );
    if (!verified.connected) {
      state = state.copyWith(
        youtube: PlatformAccountStatus(
          platform: ContentPlatform.youtube,
          connected: false,
          clientIdConfigured: true,
          statusMessage: verified.error ??
              (isRu
                  ? 'Проверка подключения к YouTube Data API v3 не пройдена (Не проверено).'
                  : 'YouTube Data API v3 verification failed (Unverified).'),
        ),
        errorBanner: verified.error,
      );
      return;
    }

    final resolvedChannel =
        (channelName != null && channelName.trim().isNotEmpty)
            ? channelName.trim()
            : (verified.channelTitle ?? 'YouTube Channel');

    vault.setSecret(_kYoutubeAccessToken, token);
    if (resolvedRefresh.isNotEmpty) {
      vault.setSecret(_kYoutubeRefreshToken, resolvedRefresh);
    }
    if (expiresAtIso != null) {
      vault.setSecret(_kYoutubeExpiresAt, expiresAtIso);
    }
    if (resolvedRefresh.isEmpty) vault.deleteSecret(_kYoutubeRefreshToken);
    if (expiresAtIso == null) vault.deleteSecret(_kYoutubeExpiresAt);
    vault.setSecret(_kYoutubeChannelName, resolvedChannel);
    vault.setSecret(_kYoutubeChannelId, verified.channelId ?? '');
    if (oauthAccessToken?.trim().isNotEmpty == true) scopes = const [];
    vault.setSecret(_kYoutubeScopes, scopes.join(' '));

    state = state.copyWith(
      youtube: PlatformAccountStatus(
        platform: ContentPlatform.youtube,
        connected: true,
        clientIdConfigured: true,
        username: resolvedChannel,
        userId: verified.channelId,
        scopes: scopes,
        expiresAtIso: expiresAtIso,
        lastVerifiedAtIso: DateTime.now().toUtc().toIso8601String(),
        hasRefreshToken: resolvedRefresh.isNotEmpty,
        statusMessage: isRu
            ? 'YouTube Data API v3 подключён и проверен ($resolvedChannel)'
            : 'YouTube Data API v3 connected and verified ($resolvedChannel)',
      ),
      clearError: true,
    );
  }

  Future<void> connectTikTokOAuth({
    required String clientKey,
    String? clientSecret,
    String? oauthAccessToken,
    String? refreshToken,
    String? username,
    bool launchBrowserFlow = false,
    bool isRu = true,
  }) async {
    final cleanKey = clientKey.trim();
    if (cleanKey.isEmpty) {
      state = state.copyWith(
        errorBanner: isRu
            ? 'Укажите TikTok Client Key из TikTok for Developers.'
            : 'Please provide your TikTok Client Key from TikTok for Developers.',
      );
      return;
    }

    final vault = await _getVault();
    final api = await _getApiClients();
    final endpoints = ref.read(platformEndpointsProvider);
    vault.setSecret(_kTiktokClientKey, cleanKey);
    final broker = await _tiktokBroker();
    if (vault.hasSecret('tiktok.client_secret')) vault.deleteSecret('tiktok.client_secret');

    var token = oauthAccessToken?.trim() ?? '';
    var resolvedRefresh = refreshToken?.trim() ?? '';
    String? expiresAtIso;
    List<String> scopes = const [
      'user.info.basic',
      'video.publish',
      'video.upload',
    ];

    if (launchBrowserFlow && token.isEmpty) {
      final pkce = OAuthPkcePair.generate();
      final challenge = OAuthPkcePair.sha256Bytes(utf8.encode(pkce.codeVerifier))
          .map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
      if (broker == null) {
        state = state.copyWith(tiktok: state.tiktok.copyWith(clientIdConfigured: false,
          statusMessage: isRu ? 'Требуется внешний OAuth broker TikTok.' : 'TikTok OAuth broker configuration required.'));
        return;
      }
      final flowRes = await _runLoopbackOAuthBrowserFlow(
        expectedState: pkce.state,
        authorizeUrlBuilder: (redirectUri) =>
            '${endpoints.tiktokAuthorizeUrl}'
            '?client_key=${Uri.encodeComponent(cleanKey)}'
            '&redirect_uri=${Uri.encodeComponent(redirectUri)}'
            '&response_type=code'
            '&scope=${Uri.encodeComponent(scopes.join(","))}'
            '&state=${Uri.encodeComponent(pkce.state)}'
            '&code_challenge=$challenge'
            '&code_challenge_method=S256',
      );
      if (flowRes != null) {
        if (flowRes.error != null) {
          state = state.copyWith(errorBanner: flowRes.error);
          return;
        }
        if (flowRes.accessToken != null && flowRes.accessToken!.isNotEmpty) {
          token = flowRes.accessToken!;
        } else if (flowRes.code != null && flowRes.code!.isNotEmpty) {
          final exch = await broker.exchange(clientKey: cleanKey, code: flowRes.code!,
            redirectUri: flowRes.redirectUri, verifier: pkce.codeVerifier, isRu: isRu);
          if (exch.bundle == null) {
            state = state.copyWith(errorBanner: exch.error);
            return;
          }
          token = exch.bundle!.accessToken;
          resolvedRefresh = exch.bundle!.refreshToken ?? resolvedRefresh;
          expiresAtIso = exch.bundle!.expiresAtIso;
          scopes = exch.bundle!.scopes;
        }
      }
    }

    if (token.isEmpty) {
      state = state.copyWith(
        tiktok: state.tiktok.copyWith(
          clientIdConfigured: true,
          connected: false,
          statusMessage: isRu
              ? 'TikTok Client Key сохранён (Статус: Не проверено). Авторизуйтесь через TikTok Login Kit v2 (Authorization Code + PKCE).'
              : 'TikTok Client Key saved (Status: Unverified). Authorize via TikTok Login Kit v2 (Authorization Code + PKCE).',
        ),
      );
      return;
    }

    // Real verification against GET /v2/user/info/
    final verified = await api.verifyTikTokAccount(
      accessToken: token,
      isRu: isRu,
    );
    if (!verified.connected) {
      state = state.copyWith(
        tiktok: PlatformAccountStatus(
          platform: ContentPlatform.tiktok,
          connected: false,
          clientIdConfigured: true,
          statusMessage: verified.error ??
              (isRu
                  ? 'Проверка подключения к TikTok API не пройдена (Не проверено).'
                  : 'TikTok API verification failed (Unverified).'),
        ),
        errorBanner: verified.error,
      );
      return;
    }

    final resolvedUser = (username != null && username.trim().isNotEmpty)
        ? username.trim()
        : (verified.displayName ?? '@tiktok_creator');

    vault.setSecret(_kTiktokAccessToken, token);
    if (resolvedRefresh.isNotEmpty) {
      vault.setSecret(_kTiktokRefreshToken, resolvedRefresh);
    }
    if (expiresAtIso != null) {
      vault.setSecret(_kTiktokExpiresAt, expiresAtIso);
    }
    if (resolvedRefresh.isEmpty) vault.deleteSecret(_kTiktokRefreshToken);
    if (expiresAtIso == null) vault.deleteSecret(_kTiktokExpiresAt);
    vault.setSecret(_kTiktokUsername, resolvedUser);
    vault.setSecret(_kTiktokOpenId, verified.openId ?? '');
    if (oauthAccessToken?.trim().isNotEmpty == true) scopes = const [];
    vault.setSecret(_kTiktokScopes, scopes.join(' '));

    state = state.copyWith(
      tiktok: PlatformAccountStatus(
        platform: ContentPlatform.tiktok,
        connected: true,
        clientIdConfigured: true,
        username: resolvedUser,
        userId: verified.openId,
        scopes: scopes,
        expiresAtIso: expiresAtIso,
        lastVerifiedAtIso: DateTime.now().toUtc().toIso8601String(),
        hasRefreshToken: resolvedRefresh.isNotEmpty,
        statusMessage: isRu
            ? 'TikTok Login Kit & Content Posting API v2 подключены ($resolvedUser)'
            : 'TikTok Login Kit & Content Posting API v2 connected ($resolvedUser)',
      ),
      clearError: true,
    );
  }

  Future<
      ({
        String? code,
        String? accessToken,
        String redirectUri,
        String? error,
      })?> _runLoopbackOAuthBrowserFlow({
    required String expectedState,
    required String Function(String redirectUri) authorizeUrlBuilder,
    bool allowImplicit = false,
  }) async {
    HttpServer? server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      final redirectUri = 'http://127.0.0.1:$port/callback';
      final url = authorizeUrlBuilder(redirectUri);

      final completer = Completer<
          ({
            String? code,
            String? accessToken,
            String redirectUri,
            String? error,
          })?>();
      final timer = Timer(const Duration(seconds: 25), () {
        if (!completer.isCompleted) completer.complete(null);
      });

      server.listen((HttpRequest request) async {
        final qp = request.uri.queryParameters;
        final codeParam = qp['code'];
        final tokenParam = allowImplicit ? qp['access_token'] : null;
        if (request.uri.path != '/callback' && !(allowImplicit && request.uri.path == '/token')) {
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        final stateParam = qp['state'];
        final errParam = qp['error'];

        if (allowImplicit && request.uri.path == '/callback' &&
            codeParam == null &&
            tokenParam == null &&
            errParam == null) {
          request.response.headers.contentType = ContentType.html;
          request.response.write(
            '<!DOCTYPE html><html><body><h3>Vexumi OAuth</h3>'
            '<script>if(location.hash.length>1){location.replace("/token?"+location.hash.substring(1));}</script>'
            '</body></html>',
          );
          await request.response.close();
          return;
        }

        if (errParam != null && errParam.isNotEmpty && stateParam == expectedState) {
          request.response.headers.contentType = ContentType.html;
          request.response.write('<html><body>OAuth Error</body></html>');
          await request.response.close();
          if (!completer.isCompleted) {
            completer.complete((
              code: null,
              accessToken: null,
              redirectUri: redirectUri,
              error: 'OAuth authorization denied.',
            ));
          }
          return;
        }

        if (codeParam != null || tokenParam != null || errParam != null) {
          if (stateParam != expectedState) {
            request.response.statusCode = 400;
            await request.response.close();
            if (!completer.isCompleted) {
              completer.complete((
                code: null,
                accessToken: null,
                redirectUri: redirectUri,
                error: 'OAuth CSRF state mismatch — authorization rejected.',
              ));
            }
            return;
          }
          request.response.headers.contentType = ContentType.html;
          request.response
              .write('<html><body>Connected to Vexumi Studio.</body></html>');
          await request.response.close();
          if (!completer.isCompleted) {
            completer.complete((
              code: codeParam,
              accessToken: tokenParam,
              redirectUri: redirectUri,
              error: null,
            ));
          }
        } else {
          await request.response.close();
        }
      });

      await ref.read(platformOAuthBrowserProvider)(Uri.parse(url));
      final res = await completer.future;
      timer.cancel();
      await server.close(force: true);
      return res;
    } catch (_) {
      await server?.close(force: true);
      return null;
    }
  }

  Future<void> fetchTwitchVods() async {
    final vault = await _getVault();
    final endpoints = ref.read(platformEndpointsProvider);
    final clientId = vault.getSecret(_kTwitchClientId);
    var token = vault.getSecret(_kTwitchAccessToken);
    final userId = vault.getSecret(_kTwitchUserId);

    final fetched = <TwitchVodItem>[];
    if (clientId != null &&
        token != null &&
        userId != null &&
        userId.isNotEmpty &&
        userId != 'local_twitch_user') {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final uri = Uri.parse(
            '${endpoints.twitchHelixBaseUrl}/videos?user_id=${Uri.encodeComponent(userId)}&first=20&type=archive');
        var req = await client.getUrl(uri);
        req.headers.set('Client-Id', clientId);
        req.headers.set('Authorization', 'Bearer $token');
        var resp = await req.close().timeout(const Duration(seconds: 10));

        // If 401 and we have a refresh token, attempt automatic token refresh once
        if (resp.statusCode == 401 &&
            (vault.getSecret(_kTwitchRefreshToken)?.isNotEmpty ?? false)) {
          await resp.drain<void>();
          final refreshed =
              await refreshPlatformToken(ContentPlatform.twitch, isRu: true);
          if (refreshed) {
            token = vault.getSecret(_kTwitchAccessToken);
            if (token != null) {
              req = await client.getUrl(uri);
              req.headers.set('Client-Id', clientId);
              req.headers.set('Authorization', 'Bearer $token');
              resp = await req.close().timeout(const Duration(seconds: 10));
            }
          }
        }

        if (resp.statusCode == 401 ||
            resp.statusCode == 403 ||
            resp.statusCode == 429) {
          final errBody = await resp.transform(utf8.decoder).join();
          state = state.copyWith(
            errorBanner: vault.redactSecrets(
              'Twitch Helix VOD API HTTP ${resp.statusCode}: $errBody',
            ),
          );
        } else if (resp.statusCode >= 200 && resp.statusCode < 300) {
          final body = await resp.transform(utf8.decoder).join();
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          final list = decoded['data'] as List<dynamic>? ?? const [];
          for (final raw in list) {
            final item = raw as Map<String, dynamic>;
            final viewable = item['viewable']?.toString() ?? 'public';
            if (viewable != 'public' && item['user_id']?.toString() != userId) {
              continue; // Respect VOD access restrictions
            }
            fetched.add(
              TwitchVodItem(
                id: item['id']?.toString() ?? 'vod',
                title: item['title']?.toString() ?? 'Twitch Broadcast',
                createdAt:
                    DateTime.tryParse(item['created_at']?.toString() ?? '') ??
                        DateTime.now(),
                durationUs:
                    _parseTwitchDurationUs(item['duration']?.toString() ?? ''),
                viewCount: (item['view_count'] as num?)?.toInt() ?? 0,
                streamUrl: item['url']?.toString(),
              ),
            );
          }
        }
      } catch (e) {
        state = state.copyWith(
          errorBanner: vault.redactSecrets('Twitch VOD fetch error: $e'),
        );
      } finally {
        client.close(force: true);
      }
    }

    final existingLocal =
        state.twitchVods.where((v) => v.localFilePath != null).toList();
    state = state.copyWith(twitchVods: [...existingLocal, ...fetched]);
  }

  int _parseTwitchDurationUs(String raw) {
    final reg = RegExp(r'(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?');
    final m = reg.firstMatch(raw);
    if (m == null) return 60 * 1000000;
    final h = int.tryParse(m.group(1) ?? '0') ?? 0;
    final min = int.tryParse(m.group(2) ?? '0') ?? 0;
    final s = int.tryParse(m.group(3) ?? '0') ?? 0;
    return ((h * 3600) + (min * 60) + s) * 1000000;
  }

  Future<TwitchVodItem?> registerLocalStreamRecording(String filePath) async {
    final file = File(filePath);
    if (!file.existsSync()) return null;

    final assets =
        await ref.read(projectProvider.notifier).importMediaFiles([filePath]);
    final asset = assets.firstOrNull;
    final durUs = asset?.durationUs ?? (120 * 1000000);

    final vod = TwitchVodItem(
      id: 'local_vod_${DateTime.now().microsecondsSinceEpoch}',
      title: p.basenameWithoutExtension(filePath),
      createdAt: file.lastModifiedSync(),
      durationUs: durUs,
      viewCount: 0,
      thumbnailPath: asset?.thumbnailPath,
      localFilePath: filePath,
      gameName: 'Local Stream Recording',
    );

    state = state.copyWith(
      twitchVods: [
        vod,
        ...state.twitchVods.where((v) => v.localFilePath != filePath),
      ],
    );
    return vod;
  }

  Future<List<StreamClipProposal>> generateClipsFromStream({
    required TwitchVodItem vod,
    required AutoClipConfig config,
    bool isRu = true,
  }) async {
    bool aiOff() => ref.read(settingsProvider).aiDisabled;
    final localPath = vod.localFilePath;
    if (localPath == null || !File(localPath).existsSync()) {
      state = state.copyWith(
        errorBanner: isRu
            ? 'Официальный Twitch Helix API предоставляет метаданные VOD («${vod.title}»), но не разрешает прямое скачивание видеопотока сторонними приложениями. Скачайте запись из панели автора Twitch или выберите локальный файл OBS через «Файл VOD».'
            : 'The official Twitch Helix API provides VOD metadata ("${vod.title}") but does not permit third-party direct video downloading. Download your VOD from Twitch Creator Dashboard or select a local OBS recording via "Local VOD".',
      );
      return const [];
    }
    if (aiOff()) return const [];

    state = state.copyWith(
      isAnalyzingStream: true,
      streamAnalysisProgress: 0.1,
      clearError: true,
    );

    try {
      final projNotifier = ref.read(projectProvider.notifier);
      final imported = await projNotifier.importMediaFiles([localPath]);
      final asset = imported.firstOrNull;
      if (asset == null) {
        state = state.copyWith(isAnalyzingStream: false);
        return const [];
      }

      state = state.copyWith(streamAnalysisProgress: 0.35);

      final aiNotifier = ref.read(vexumiAiProvider.notifier);
      final analysis = await aiNotifier.analyzeVideoAsset(
        asset,
        language: config.subtitleLanguage,
      );

      if (aiOff()) {
        state = state.copyWith(isAnalyzingStream: false);
        return const [];
      }
      state = state.copyWith(streamAnalysisProgress: 0.8);

      final highlights = analysis?.highlights ?? const <HighlightMoment>[];
      final proposals = <StreamClipProposal>[];
      final targetDurUs = config.preferredDurationSec * 1000000;

      for (var i = 0;
          i < math.min(config.targetClipCount, highlights.length);
          i++) {
        final h = highlights[i];
        final startUs = h.startUs;
        final endUs = math.min(
          asset.durationUs,
          math.max(startUs + 4000000, startUs + targetDurUs),
        );
        proposals.add(
          StreamClipProposal(
            id: 'proposal_${DateTime.now().microsecondsSinceEpoch}_$i',
            sourceVodId: vod.id,
            sourceFilePath: localPath,
            title: isRu
                ? '${vod.title} — ${h.titleRu}'
                : '${vod.title} — ${h.titleEn}',
            startUs: startUs,
            endUs: endUs,
            reason: isRu ? h.reasonRu : h.reasonEn,
            confidence: h.confidence,
            aspectRatio: config.aspectPreset,
            thumbnailPath: asset.thumbnailPath ?? vod.thumbnailPath,
          ),
        );
      }

      if (proposals.isEmpty) {
        proposals.add(
          StreamClipProposal(
            id: 'proposal_${DateTime.now().microsecondsSinceEpoch}_0',
            sourceVodId: vod.id,
            sourceFilePath: localPath,
            title: '${vod.title} — Highlight #1',
            startUs: 0,
            endUs: math.min(asset.durationUs, targetDurUs),
            reason: isRu
                ? 'Основной динамичный фрагмент стрима'
                : 'Primary stream highlight segment',
            confidence: 0.84,
            aspectRatio: config.aspectPreset,
            thumbnailPath: asset.thumbnailPath ?? vod.thumbnailPath,
          ),
        );
      }

      state = state.copyWith(
        isAnalyzingStream: false,
        streamAnalysisProgress: 1.0,
        clipProposals: [...proposals, ...state.clipProposals],
      );
      return proposals;
    } catch (e) {
      state = state.copyWith(
        isAnalyzingStream: false,
        errorBanner: 'Stream analysis error: $e',
      );
      return const [];
    }
  }

  Future<void> acceptOrEditProposal(
    StreamClipProposal proposal, {
    required bool openInEditor,
    bool addAutoSubtitles = true,
  }) async {
    final projNotifier = ref.read(projectProvider.notifier);
    final repo = ref.read(projectRepositoryProvider);

    final w = proposal.aspectRatio.width;
    final h = proposal.aspectRatio.height;

    final supportDir = await getApplicationSupportDirectory();
    final projectsDir = Directory(p.join(supportDir.path, 'projects'));
    if (!projectsDir.existsSync()) {
      projectsDir.createSync(recursive: true);
    }
    final safeName =
        proposal.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
    final filePath = p.join(
      projectsDir.path,
      '${safeName}_${DateTime.now().millisecondsSinceEpoch}.vxproj',
    );

    final assetId = 'asset_${DateTime.now().microsecondsSinceEpoch}';
    final asset = MediaAsset(
      id: assetId,
      filePath: proposal.sourceFilePath,
      name: p.basename(proposal.sourceFilePath),
      type: MediaAssetType.video,
      durationUs: math.max(proposal.endUs, 60 * 1000000),
      width: 1920,
      height: 1080,
      hasVideo: true,
      hasAudio: true,
      thumbnailPath: proposal.thumbnailPath,
    );

    const vTrackId = 'v1';
    const tTrackId = 't1';
    final clipDurUs = math.max(1000000, proposal.durationUs);

    final videoClip = TimelineClip(
      id: 'clip_stream_${DateTime.now().microsecondsSinceEpoch}',
      assetId: assetId,
      trackId: vTrackId,
      kind: ClipKind.video,
      name: proposal.title,
      timelineStartUs: 0,
      durationUs: clipDurUs,
      sourceInUs: proposal.startUs,
      maxSourceDurationUs: math.max(proposal.endUs, 60 * 1000000),
      transform: ClipTransform(
        scaleX: proposal.aspectRatio == TargetAspectPreset.vertical9x16
            ? 1.55
            : 1.0,
        scaleY: proposal.aspectRatio == TargetAspectPreset.vertical9x16
            ? 1.55
            : 1.0,
      ),
    );

    final clips = <TimelineClip>[videoClip];
    if (addAutoSubtitles) {
      clips.add(
        TimelineClip(
          id: 'clip_sub_${DateTime.now().microsecondsSinceEpoch}',
          trackId: tTrackId,
          kind: ClipKind.text,
          name: proposal.reason,
          timelineStartUs: 0,
          durationUs: math.min(clipDurUs, 4000000),
          transform: const ClipTransform(posX: 0.0, posY: 0.42),
          textData: ClipTextData(
            content: proposal.reason,
            fontSize: 52,
            fontFamily: 'Google Sans',
            strokeEnabled: true,
            strokeWidth: 2.5,
            animation: TextAnimationPreset.popUp,
          ),
        ),
      );
    }

    final newProject = VideoProject(
      id: 'proj_${DateTime.now().microsecondsSinceEpoch}',
      name: proposal.title,
      filePath: filePath,
      width: w,
      height: h,
      fps: FrameRate.fps30,
      assets: [asset],
      tracks: const [
        TimelineTrack(
          id: tTrackId,
          name: 'Subtitles',
          kind: TrackKind.text,
          order: 0,
        ),
        TimelineTrack(
          id: vTrackId,
          name: 'Video 1',
          kind: TrackKind.video,
          order: 1,
        ),
        TimelineTrack(
          id: 'a1',
          name: 'Audio 1',
          kind: TrackKind.audio,
          order: 2,
        ),
      ],
      clips: clips,
    );

    await repo.saveProject(newProject, filePath);

    state = state.copyWith(
      clipProposals: state.clipProposals.map((c) {
        if (c.id == proposal.id) {
          return c.copyWith(
            status: ProposalStatus.accepted,
            createdProjectPath: filePath,
          );
        }
        return c;
      }).toList(),
    );

    if (openInEditor) {
      await projNotifier.openProject(filePath);
    } else {
      projNotifier.refreshRecentProjects();
    }
  }

  void rejectProposal(String proposalId) {
    state = state.copyWith(
      clipProposals: state.clipProposals.map((c) {
        if (c.id == proposalId) {
          return c.copyWith(status: ProposalStatus.rejected);
        }
        return c;
      }).toList(),
    );
  }

  PublishFormatCheckResult validateProjectForDestination(
    VideoProject project,
    PublishDestination destination, {
    bool isRu = true,
  }) {
    final warnings = <String>[];
    final errors = <String>[];

    final isVertical = project.height > project.width;
    final isSquare = project.width == project.height;
    final durSec = project.totalDurationUs / 1000000.0;

    if (project.clips.isEmpty) {
      errors.add(isRu
          ? 'Таймлайн пуст. Добавьте хотя бы один клип перед публикацией.'
          : 'Timeline is empty. Add at least one clip before publishing.');
    }

    switch (destination) {
      case PublishDestination.youtubeShorts:
        if (!isVertical && !isSquare) {
          warnings.add(isRu
              ? 'Для YouTube Shorts рекомендуется вертикальный формат 9:16 (1080×1920).'
              : 'YouTube Shorts recommends a 9:16 vertical aspect ratio (1080×1920).');
        }
        if (durSec > 180) {
          warnings.add(isRu
              ? 'Длительность превышает 3 минуты — ролик может быть опубликован как обычное видео YouTube.'
              : 'Duration exceeds 3 minutes — video may be categorized as a standard YouTube video.');
        }
      case PublishDestination.tiktok:
        if (!isVertical) {
          warnings.add(isRu
              ? 'Для TikTok рекомендуется вертикальное соотношение сторон 9:16 (1080×1920).'
              : 'TikTok recommends a 9:16 vertical aspect ratio (1080×1920).');
        }
        if (durSec > 600) {
          warnings.add(isRu
              ? 'Длительность превышает 10 минут (лимит TikTok API).'
              : 'Duration exceeds 10 minutes (TikTok API limit).');
        }
      case PublishDestination.youtubeVideo:
        if (isVertical) {
          warnings.add(isRu
              ? 'Проект имеет вертикальный формат 9:16. Возможно, лучше выбрать YouTube Shorts.'
              : 'Project is 9:16 vertical. Consider selecting YouTube Shorts.');
        }
      case PublishDestination.instagramReels:
        if (!isVertical) {
          warnings.add(isRu
              ? 'Для вертикальной версии Reels выберите 9:16.'
              : 'Choose 9:16 for a vertical Reels export.');
        }
      case PublishDestination.localFile:
        break;
    }

    return PublishFormatCheckResult(
      isValid: errors.isEmpty,
      warnings: warnings,
      errors: errors,
    );
  }

  PublishMetadataDraft suggestMetadataForProject(
    VideoProject project,
    PublishDestination destination, {
    bool isRu = true,
  }) {
    final textClips = project.clips
        .where((c) => c.kind == ClipKind.text && c.textData != null)
        .map((c) => c.textData!.content)
        .toList();
    final hook = textClips.isNotEmpty ? textClips.first : project.name;

    final hashtags = switch (destination) {
      PublishDestination.youtubeShorts => [
          '#shorts',
          '#gaming',
          '#highlights',
          '#vexumi',
        ],
      PublishDestination.tiktok => [
          '#fyp',
          '#tiktokgaming',
          '#clips',
          '#highlights',
          '#vexumi',
        ],
      PublishDestination.youtubeVideo => [
          '#gaming',
          '#highlights',
          '#stream',
        ],
      PublishDestination.instagramReels => ['#reels', '#vexumi'],
      PublishDestination.localFile => [
          '#vexumi',
        ],
    };

    final title = hook.length > 70 ? '${hook.substring(0, 67)}...' : hook;
    final description = isRu
        ? '$hook\n\nСмонтировано в Vexumi Studio.\n${hashtags.join(" ")}'
        : '$hook\n\nEdited with Vexumi Studio.\n${hashtags.join(" ")}';

    return PublishMetadataDraft(
      title: title,
      description: description,
      hashtags: hashtags,
      destination: destination,
    );
  }

  /// Cancels an active export or upload operation.
  void cancelActivePublish({bool isRu = true}) {
    _activePublishCancelToken?.cancel();
    _activePublishCancelToken = null;
    try {
      ref.read(exportProvider.notifier).cancelExport();
    } catch (_) {}
    state = state.copyWith(
      isPublishing: false,
      publishStatusMessage: isRu
          ? 'Экспорт / публикация отменены пользователем.'
          : 'Export / publication cancelled by user.',
    );
  }

  /// Clears a staged verified export artifact if the user wants to edit
  /// settings before uploading.
  void discardVerifiedExport() {
    state = state.copyWith(
      clearVerifiedArtifact: true,
      clearPendingDraft: true,
      clearPublishStatus: true,
    );
  }

  /// Inspects the rendered file through FFmpeg without using project settings.
  Future<VerifiedExportArtifact> verifyExportedMp4File(
    String filePath,
    VideoProject project,
    PublishDestination destination, {
    required bool isRu,
  }) async {
    try {
      final media = await VerifiedPublishMedia.probe(filePath);
      return _artifactFor(filePath, media, destination);
    } on Exception catch (error) {
      final reason = error is FormatException ? error.message : null;
      return VerifiedExportArtifact(
        filePath: filePath,
        fileSizeBytes: 0,
        width: 0,
        height: 0,
        durationUs: 0,
        videoCodec: 'unknown',
        audioCodec: 'unknown',
        containerValid: false,
        idempotencyKey: '',
        validationErrors: [
          if (isRu)
            'Не удалось проверить MP4.'
          else
            'Could not verify the MP4 file.',
          ?reason,
        ],
      );
    } on StateError {
      return VerifiedExportArtifact(
        filePath: filePath,
        fileSizeBytes: 0,
        width: 0,
        height: 0,
        durationUs: 0,
        videoCodec: 'unknown',
        audioCodec: 'unknown',
        containerValid: false,
        idempotencyKey: '',
        validationErrors: [
          isRu
              ? 'Нативная проверка MP4 недоступна.'
              : 'The native MP4 probe is unavailable.',
        ],
      );
    }
  }

  VerifiedExportArtifact _artifactFor(
    String path,
    VerifiedPublishMedia media,
    PublishDestination destination,
  ) => VerifiedExportArtifact(
    filePath: path,
    fileSizeBytes: media.fingerprint.size,
    width: media.displayWidth,
    height: media.displayHeight,
    durationUs: media.videoDurationUs ?? media.containerDurationUs ?? 0,
    videoCodec: media.videoCodec ?? 'unknown',
    audioCodec: media.audioCodec ?? (media.hasAudio ? 'unknown' : 'none'),
    containerValid: true,
    idempotencyKey: media.idempotencyKey(destination.name),
    media: media,
  );

  /// Stage 1 of the publication sequence:
  ///  1. Renders the project to MP4 at the project's actual resolution (never
  ///     silently forcing a 16:9 project into 9:16 without user preview) and
  ///     waits for the MP4 file to complete.
  ///  2. Verifies the file's existence, MP4 container validity, format,
  ///     duration, and byte size.
  ///  3. Stores [VerifiedExportArtifact] in state so the UI can display the
  ///     final parameters and request explicit confirmation before uploading.
  Future<VerifiedExportArtifact?> prepareAndVerifyExportForPublish({
    required PublishMetadataDraft draft,
    bool isRu = true,
    VideoProject? projectOverride,
    String? exportedPath,
    VerifiedPublishMedia? verifiedMedia,
  }) async {
    if (state.isPublishing) return null;
    final proj = projectOverride ?? ref.read(projectProvider).project;
    final cancelToken = AiCancellationToken();
    _activePublishCancelToken = cancelToken;

    // Reset resumable session IDs only when preparing a different file/draft
    state = state.copyWith(
      isPublishing: true,
      publishProgress: 0.05,
      publishStatusMessage: exportedPath != null
          ? (isRu ? 'Проверка готового MP4…' : 'Verifying exported MP4…')
          : isRu
          ? 'Рендеринг MP4 (${proj.width}×${proj.height}, ${proj.fps.label})...'
          : 'Rendering MP4 (${proj.width}×${proj.height}, ${proj.fps.label})...',
      clearVerifiedArtifact: true,
      clearPendingDraft: true,
      clearResumableSession: true,
      clearTikTokPublishId: true,
      clearError: true,
      canRetryLastUpload: false,
    );

    try {
      String outputPath = exportedPath ?? draft.localOutputPath?.trim() ?? '';
      if (outputPath.isEmpty) {
        final docs = await getApplicationDocumentsDirectory();
        final exportsDir = Directory(p.join(docs.path, 'VexumiExports'));
        if (!exportsDir.existsSync()) {
          exportsDir.createSync(recursive: true);
        }
        final safeTitle =
            draft.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
        outputPath = p.join(
          exportsDir.path,
          '${safeTitle.isEmpty ? "vexumi_export" : safeTitle}_${DateTime.now().millisecondsSinceEpoch}.mp4',
        );
      }

      // Requirement 8: Never silently change a horizontal project's resolution
      // to vertical without preview & confirmation in the editor.
      final targetW = proj.width;
      final targetH = proj.height;

      // If outputPath does not already exist as a pre-rendered valid MP4, run
      // the native export and await its completion.
      final existingFile = File(outputPath);
      final alreadyValidPreRendered = exportedPath == null &&
          existingFile.existsSync() &&
          existingFile.lengthSync() >= 32 &&
          (await verifyExportedMp4File(outputPath, proj, draft.destination,
                  isRu: isRu))
              .isValid;

      if (exportedPath == null && !alreadyValidPreRendered) {
        final started = ref.read(exportProvider.notifier).startExport(
              ExportConfig(
                outputPath: outputPath,
                width: targetW,
                height: targetH,
                fps: proj.fps,
                videoBitrateKbps: 12000,
              ),
              projectOverride: proj,
            );
        if (!started) {
          final exportErr = ref.read(exportProvider).errorMessage;
          state = state.copyWith(
            isPublishing: false,
            errorBanner: isRu
                ? 'Не удалось запустить рендеринг MP4: $exportErr'
                : 'Failed to start MP4 export: $exportErr',
          );
          return null;
        }

        // Wait for the native export job to complete (state >= 2)
        while (true) {
          if (cancelToken.isCancelled) {
            state = state.copyWith(isPublishing: false);
            return null;
          }
          final exp = ref.read(exportProvider);
          if (exp.isRunning) {
            state = state.copyWith(
              publishProgress: (exp.progress * 0.85).clamp(0.05, 0.85),
              publishStatusMessage: isRu
                  ? 'Рендеринг MP4: ${(exp.progress * 100).toStringAsFixed(0)}% (${exp.currentFrame}/${exp.totalFrames})'
                  : 'Rendering MP4: ${(exp.progress * 100).toStringAsFixed(0)}% (${exp.currentFrame}/${exp.totalFrames})',
            );
            await Future<void>.delayed(const Duration(milliseconds: 60));
            continue;
          }
          if (exp.isCancelled) {
            state = state.copyWith(
              isPublishing: false,
              publishStatusMessage: isRu
                  ? 'Рендеринг MP4 отменён.'
                  : 'MP4 export cancelled.',
            );
            return null;
          }
          if (exp.isFailed) {
            state = state.copyWith(
              isPublishing: false,
              errorBanner: isRu
                  ? 'Ошибка рендеринга MP4: ${exp.errorMessage}'
                  : 'MP4 export failed: ${exp.errorMessage}',
            );
            return null;
          }
          if (exp.isCompleted) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      }

      // Verify the rendered MP4 file on disk
      if (verifiedMedia != null &&
          !await verifiedMedia.matchesFile(outputPath)) {
        if (cancelToken.isCancelled) return null;
        state = state.copyWith(
          isPublishing: false,
          errorBanner: isRu
              ? 'MP4 изменился или недоступен. Проверьте файл повторно.'
              : 'The MP4 changed or is unavailable. Verify the file again.',
        );
        return null;
      }
      final verified = verifiedMedia != null
          ? _artifactFor(outputPath, verifiedMedia, draft.destination)
          : await verifyExportedMp4File(
              outputPath,
              proj,
              draft.destination,
              isRu: isRu,
            );
      if (cancelToken.isCancelled) return null;

      if (!verified.isValid) {
        state = state.copyWith(
          isPublishing: false,
          verifiedExportArtifact: verified,
          errorBanner: verified.validationErrors.join(' '),
        );
        return verified;
      }

      final updatedDraft = draft.copyWith(localOutputPath: outputPath);
      final metaPath = '$outputPath.meta.json';
      await File(metaPath).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'projectName': proj.name,
          'title': updatedDraft.title,
          'description': updatedDraft.description,
          'hashtags': updatedDraft.hashtags,
          'tags': updatedDraft.tags,
          'language': updatedDraft.language,
          'media': verified.media?.toJson(),
          'destination': updatedDraft.destination.name,
          'privacy': updatedDraft.youtubePrivacy.name,
          'category': updatedDraft.category,
          'width': verified.width,
          'height': verified.height,
          'durationUs': verified.durationUs,
          'fileSizeBytes': verified.fileSizeBytes,
          'videoCodec': verified.videoCodec,
          'audioCodec': verified.audioCodec,
          'idempotencyKey': verified.idempotencyKey,
          'exportedAt': DateTime.now().toIso8601String(),
        }),
      );

      final isLocalOnly = draft.destination.isLocalOnly;
      state = state.copyWith(
        isPublishing: false,
        publishProgress: isLocalOnly ? 1.0 : 0.90,
        verifiedExportArtifact: verified,
        pendingUploadDraft: updatedDraft,
        lastPublishedFilePath: outputPath,
        publishStatusMessage: isLocalOnly
            ? (isRu
                ? 'MP4 успешно экспортирован и проверен (${verified.width}×${verified.height}, ${verified.durationSec.toStringAsFixed(1)} сек, ${verified.fileSizeMb.toStringAsFixed(2)} МБ): $outputPath'
                : 'MP4 exported and verified (${verified.width}×${verified.height}, ${verified.durationSec.toStringAsFixed(1)}s, ${verified.fileSizeMb.toStringAsFixed(2)} MB): $outputPath')
            : (isRu
                ? 'MP4 готов и проверен (${verified.width}×${verified.height}, ${verified.durationSec.toStringAsFixed(1)} сек, ${verified.fileSizeMb.toStringAsFixed(2)} МБ). Проверьте параметры ниже и подтвердите отправку на платформу.'
                : 'MP4 rendered and verified (${verified.width}×${verified.height}, ${verified.durationSec.toStringAsFixed(1)}s, ${verified.fileSizeMb.toStringAsFixed(2)} MB). Review parameters below and confirm platform upload.'),
      );
      return verified;
    } catch (e) {
      final vault = await _getVault();
      state = state.copyWith(
        isPublishing: false,
        errorBanner: vault.redactSecrets('Export verification failed: $e'),
      );
      return null;
    } finally {
      _activePublishCancelToken = null;
    }
  }

  /// Stage 2 of the publication sequence:
  /// Uploads the verified MP4 artifact ([state.verifiedExportArtifact]) after
  /// explicit user confirmation. Never reports success until the platform API
  /// confirms publication.
  Future<PlatformUploadResult> confirmAndUploadVerifiedExport({
    bool isRu = true,
  }) async {
    final artifact = state.verifiedExportArtifact;
    final draft = state.pendingUploadDraft;
    if (state.isPublishing) return const PlatformUploadResult(success: false);
    if (artifact == null || !artifact.isValid || draft == null) {
      final msg = isRu
          ? 'Сначала выполните экспорт и проверку MP4 перед загрузкой на платформу.'
          : 'Please export and verify the MP4 file before uploading to the platform.';
      state = state.copyWith(errorBanner: msg);
      return PlatformUploadResult(success: false, errorMessage: msg);
    }

    state = state.copyWith(isPublishing: true);
    if (artifact.media == null ||
        !await artifact.media!.matchesFile(artifact.filePath)) {
      final msg = isRu
          ? 'MP4 изменился или недоступен. Проверьте файл повторно.'
          : 'The MP4 changed or is unavailable. Verify the file again.';
      state = state.copyWith(
        isPublishing: false,
        clearVerifiedArtifact: true,
        clearPendingDraft: true,
        clearResumableSession: true,
        clearTikTokPublishId: true,
        canRetryLastUpload: false,
        errorBanner: msg,
      );
      return PlatformUploadResult(success: false, errorMessage: msg);
    }
    if (draft.destination == PublishDestination.localFile) {
      state = state.copyWith(isPublishing: false);
      return PlatformUploadResult(success: true, remoteUrl: artifact.filePath);
    }
    if (draft.destination == PublishDestination.instagramReels) {
      state = state.copyWith(isPublishing: false);
      return PlatformUploadResult(
        success: false,
        errorMessage: isRu
            ? 'Файл Reels готов к ручной загрузке.'
            : 'The Reels file is ready for manual upload.',
      );
    }

    final cancelToken = AiCancellationToken();
    _activePublishCancelToken = cancelToken;

    state = state.copyWith(
      isPublishing: true,
      publishProgress: 0.05,
      clearError: true,
      canRetryLastUpload: false,
    );

    try {
      final vault = await _getVault();
      final api = await _getApiClients();
      if (draft.destination == PublishDestination.youtubeVideo ||
          draft.destination == PublishDestination.youtubeShorts) {
        if (!state.youtube.connected) {
          final msg = isRu
              ? 'Аккаунт YouTube не подключён (Статус: Не проверено). Подключите OAuth 2.0 в Настройках. Локальный MP4 сохранён: ${artifact.filePath}'
              : 'YouTube account is not connected (Status: Unverified). Connect OAuth 2.0 in Settings. Local MP4 saved: ${artifact.filePath}';
          state = state.copyWith(
            isPublishing: false,
            errorBanner: msg,
          );
          return PlatformUploadResult(success: false, errorMessage: msg);
        }

        if (state.youtube.isTokenExpired && state.youtube.hasRefreshToken) {
          await refreshPlatformToken(ContentPlatform.youtube, isRu: isRu);
        }
        final token = vault.getSecret(_kYoutubeAccessToken) ?? '';
        if (token.isEmpty) {
          final msg = isRu
              ? 'Токен доступа YouTube отсутствует.'
              : 'YouTube access token is missing.';
          state = state.copyWith(isPublishing: false, errorBanner: msg);
          return PlatformUploadResult(success: false, errorMessage: msg);
        }

        final res = await api.uploadToYouTubeResumable(
          accessToken: token,
          videoFile: File(artifact.filePath),
          draft: draft,
          existingResumableSessionUri: state.activeResumableSessionUri,
          cancelToken: cancelToken,
          isRu: isRu,
          onProgress: (p, text) {
            state = state.copyWith(
              publishProgress: p.clamp(0.0, 1.0),
              publishStatusMessage: text,
            );
          },
        );

        if (res.success) {
          state = state.copyWith(
            isPublishing: false,
            publishProgress: 1.0,
            lastUploadResult: res,
            clearResumableSession: true,
            canRetryLastUpload: false,
            publishStatusMessage: isRu
                ? 'Файл принят YouTube. Обработка не подтверждена. ID: ${res.remoteVideoId}'
                : 'YouTube accepted the file. Processing is unconfirmed. ID: ${res.remoteVideoId}',
          );
        } else {
          state = state.copyWith(
            isPublishing: false,
            lastUploadResult: res,
            activeResumableSessionUri: res.resumableSessionUri,
            canRetryLastUpload: res.canSafeRetry,
            errorBanner: res.errorMessage,
          );
        }
        return res;
      }

      if (draft.destination == PublishDestination.tiktok) {
        if (!state.tiktok.connected) {
          final msg = isRu
              ? 'Аккаунт TikTok не подключён (Статус: Не проверено). Подключите TikTok Login Kit в Настройках. Локальный MP4 сохранён: ${artifact.filePath}'
              : 'TikTok account is not connected (Status: Unverified). Connect TikTok Login Kit in Settings. Local MP4 saved: ${artifact.filePath}';
          state = state.copyWith(
            isPublishing: false,
            errorBanner: msg,
          );
          return PlatformUploadResult(success: false, errorMessage: msg);
        }

        if (state.tiktok.isTokenExpired && state.tiktok.hasRefreshToken) {
          await refreshPlatformToken(ContentPlatform.tiktok, isRu: isRu);
        }
        final token = vault.getSecret(_kTiktokAccessToken) ?? '';
        if (token.isEmpty) {
          final msg = isRu
              ? 'Токен доступа TikTok отсутствует.'
              : 'TikTok access token is missing.';
          state = state.copyWith(isPublishing: false, errorBanner: msg);
          return PlatformUploadResult(success: false, errorMessage: msg);
        }

        final res = await api.uploadToTikTokContentPostingApi(
          accessToken: token,
          videoFile: File(artifact.filePath),
          draft: draft,
          existingPublishId: state.activeTikTokPublishId,
          options: draft.tiktokOptions,
          durationUs: artifact.media?.videoDurationUs ?? artifact.media?.containerDurationUs,
          cancelToken: cancelToken,
          isRu: isRu,
          onProgress: (p, text) {
            state = state.copyWith(
              publishProgress: p.clamp(0.0, 1.0),
              publishStatusMessage: text,
            );
          },
        );

        if (res.success) {
          state = state.copyWith(
            isPublishing: false,
            publishProgress: 1.0,
            lastUploadResult: res,
            clearTikTokPublishId: true,
            canRetryLastUpload: false,
            publishStatusMessage: isRu
                ? 'Успешно загружено через TikTok Content Posting API! publish_id: ${res.tiktokPublishId}'
                : 'Successfully uploaded via TikTok Content Posting API! publish_id: ${res.tiktokPublishId}',
          );
        } else {
          state = state.copyWith(
            isPublishing: false,
            lastUploadResult: res,
            activeTikTokPublishId: res.tiktokPublishId,
            canRetryLastUpload: res.canSafeRetry,
            errorBanner: res.errorMessage,
          );
        }
        return res;
      }

      return const PlatformUploadResult(success: false);
    } catch (_) {
      final msg = isRu ? 'Отправка прервана.' : 'Upload interrupted.';
      state = state.copyWith(errorBanner: msg);
      return PlatformUploadResult(success: false, errorMessage: msg);
    } finally {
      if (state.isPublishing) state = state.copyWith(isPublishing: false);
      _activePublishCancelToken = null;
    }
  }

  /// Safely retries the last interrupted upload using the stored resumable
  /// session URI (YouTube) or publish_id status check (TikTok) so no duplicate
  /// videos are created.
  Future<PlatformUploadResult> retryLastUpload({bool isRu = true}) async {
    return confirmAndUploadVerifiedExport(isRu: isRu);
  }

  /// Convenience entry point: prepares and verifies the MP4 export first.
  /// For [PublishDestination.localFile], completes immediately after MP4
  /// verification. For cloud platforms, pauses at the verified artifact stage
  /// unless [confirmImmediateUpload] is explicitly true.
  Future<bool> publishProject({
    required PublishMetadataDraft draft,
    bool isRu = true,
    bool confirmImmediateUpload = false,
  }) async {
    final verified = await prepareAndVerifyExportForPublish(
      draft: draft,
      isRu: isRu,
    );
    if (verified == null || !verified.isValid) return false;
    if (draft.destination.isLocalOnly ||
        !confirmImmediateUpload) {
      return true;
    }
    final uploadRes = await confirmAndUploadVerifiedExport(isRu: isRu);
    return uploadRes.success;
  }
}
