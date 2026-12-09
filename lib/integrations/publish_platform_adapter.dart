import 'dart:io';

import 'instagram_oauth.dart';

import '../ai/ai_models.dart';
import 'platform_integrations_service.dart';
import 'verified_publish_media.dart';

abstract interface class PublishPlatformAdapter {
  ContentPlatform get platform;
  Set<PublishOperation> get operations;
  List<PublishField> metadataFields(PublishDestination destination);
  PublishFileCompatibility checkMedia(
    PublishDestination destination,
    VerifiedPublishMedia media,
  );
  bool authorized(PlatformAccountStatus account, PublishOperation operation);
  Future<PlatformUploadResult> execute(PublishAdapterRequest request);
}

class PublishAdapterRequest {
  const PublishAdapterRequest({
    required this.client,
    required this.accessToken,
    required this.file,
    required this.media,
    required this.draft,
    required this.operation,
    required this.cancel,
    required this.record,
    required this.isRu,
    this.refresh,
    this.sessionUrl,
    this.remoteId,
    this.tiktok,
    this.instagram,
    this.accountId,
    this.containerId,
    this.publishRequested = false,
    this.confirmed = false,
  });
  final OfficialPlatformApiClients client;
  final String accessToken;
  final File file;
  final VerifiedPublishMedia media;
  final PublishMetadataDraft draft;
  final PublishOperation operation;
  final AiCancellationToken cancel;
  final void Function(PublishTransferEvent) record;
  final bool isRu;
  final Future<String?> Function()? refresh;
  final String? sessionUrl;
  final String? remoteId;
  final TikTokPostOptions? tiktok;
  final InstagramReelsOptions? instagram;
  final String? accountId;
  final String? containerId;
  final bool publishRequested;
  final bool confirmed;
}

abstract class _Adapter implements PublishPlatformAdapter {
  const _Adapter();

  @override
  List<PublishField> metadataFields(PublishDestination destination) =>
      PublishCapabilities.forDestination(destination).fields;

  @override
  PublishFileCompatibility checkMedia(
    PublishDestination destination,
    VerifiedPublishMedia media,
  ) =>
      PublishCapabilities.forDestination(destination)
          .checkMedia(media, PublishPreparation.verified, destination);
}

class YouTubePublishAdapter extends _Adapter {
  const YouTubePublishAdapter();
  @override
  ContentPlatform get platform => ContentPlatform.youtube;
  @override
  Set<PublishOperation> get operations => const {PublishOperation.youtubeVideo};

  @override
  bool authorized(PlatformAccountStatus account, PublishOperation operation) =>
      account.connected &&
      account.userId != null &&
      account.scopes.any(
        const {
          'https://www.googleapis.com/auth/youtube.upload',
          'https://www.googleapis.com/auth/youtube',
          'https://www.googleapis.com/auth/youtube.force-ssl',
          'https://www.googleapis.com/auth/youtubepartner',
        }.contains,
      );

  @override
  Future<PlatformUploadResult> execute(PublishAdapterRequest request) async {
    final id = request.remoteId;
    if (id != null) {
      return request.client.getYouTubePublicationStatus(
        accessToken: request.accessToken,
        videoId: id,
        isRu: request.isRu,
      );
    }
    if (request.draft.madeForKids == null ||
        request.draft.containsSyntheticMedia == null) {
      return const PlatformUploadResult(
        success: false,
        operationState: PublishOperationState.validationRequired,
        errorMessage: 'YouTube audience and synthetic content declarations must be explicit.',
      );
    }
    return request.client.uploadToYouTubeResumable(
      accessToken: request.accessToken,
      videoFile: request.file,
      draft: request.draft,
      onProgress: (_, _) {},
      cancelToken: request.cancel,
      inspectProcessing: true,
      automaticRetries: 2,
      existingResumableSessionUri: request.sessionUrl,
      refreshAccessToken: request.refresh,
      record: request.record,
      isRu: request.isRu,
    );
  }
}

class TikTokPublishAdapter extends _Adapter {
  const TikTokPublishAdapter();
  @override
  ContentPlatform get platform => ContentPlatform.tiktok;
  @override
  Set<PublishOperation> get operations => const {
    PublishOperation.tiktokDirectPost,
    PublishOperation.tiktokInbox,
  };

  @override
  bool authorized(PlatformAccountStatus account, PublishOperation operation) =>
      account.connected &&
      account.userId != null &&
      account.scopes.contains(
        operation == PublishOperation.tiktokInbox
            ? 'video.upload'
            : 'video.publish',
      );

  @override
  Future<PlatformUploadResult> execute(PublishAdapterRequest request) {
    if (request.remoteId == null &&
        request.operation == PublishOperation.tiktokDirectPost &&
        request.tiktok == null) {
      return Future.value(
        const PlatformUploadResult(
          success: false,
          operationState: PublishOperationState.validationRequired,
          errorMessage: 'TikTok privacy and consent are required.',
        ),
      );
    }
    return request.client.uploadToTikTokContentPostingApi(
      accessToken: request.accessToken,
      videoFile: request.file,
      draft: request.draft,
      onProgress: (_, _) {},
      cancelToken: request.cancel,
      record: request.record,
      existingPublishId: request.remoteId,
      existingUploadUrl: request.sessionUrl,
      operation: request.operation,
      options: request.tiktok,
      durationUs:
          request.media.videoDurationUs ?? request.media.containerDurationUs,
      statusChecks: 3,
      isRu: request.isRu,
    );
  }
}

class InstagramPublishAdapter extends _Adapter {
  const InstagramPublishAdapter();

  @override
  ContentPlatform get platform => ContentPlatform.instagram;

  @override
  Set<PublishOperation> get operations => const {
    PublishOperation.instagramReels,
  };

  @override
  bool authorized(PlatformAccountStatus account, PublishOperation operation) =>
      account.platform == platform &&
      operation == PublishOperation.instagramReels &&
      account.connected &&
      account.userId != null &&
      instagramPublishScopes.every(account.scopes.contains);

  @override
  Future<PlatformUploadResult> execute(PublishAdapterRequest request) =>
      request.client.publishInstagramReel(
        accessToken: request.accessToken,
        accountId: request.accountId ?? '',
        file: request.file,
        size: request.media.fingerprint.size,
        caption: publishCaption(
          request.draft.description,
          request.draft.hashtags,
        ),
        options: request.instagram ?? const InstagramReelsOptions(),
        cancel: request.cancel,
        record: request.record,
        confirmed: request.confirmed,
        containerId: request.containerId,
        publishRequested: request.publishRequested,
      );
}

PublishPlatformAdapter? publishAdapterFor(PublishDestination destination) =>
    switch (destination) {
      PublishDestination.youtubeVideo ||
      PublishDestination.youtubeShorts => const YouTubePublishAdapter(),
      PublishDestination.tiktok => const TikTokPublishAdapter(),
      PublishDestination.instagramReels => const InstagramPublishAdapter(),
      _ => null,
    };
