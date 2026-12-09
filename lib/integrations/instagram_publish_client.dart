part of 'platform_upload_clients.dart';

extension InstagramPublishClient on OfficialPlatformApiClients {
  Future<PlatformUploadResult> publishInstagramReel({
    required String accessToken,
    required String accountId,
    required File file,
    required int size,
    required String caption,
    required InstagramReelsOptions options,
    required AiCancellationToken cancel,
    required void Function(PublishTransferEvent) record,
    required bool confirmed,
    String? containerId,
    bool publishRequested = false,
  }) async {
    const reconcile = PublishOperationState.reconciliationRequired;
    if (!confirmed) {
      return _instagramFailure(
        PublishOperationState.validationRequired,
        'Confirm this Instagram Reel before sending it.',
      );
    }
    if (!_instagramId(accountId) ||
        containerId != null && !_instagramId(containerId)) {
      return _instagramFailure(reconcile, 'Invalid Instagram identifier.');
    }
    final client = HttpClient()..connectionTimeout = requestTimeout;
    final cancelSignal = Completer<void>();
    cancel.onCancel(() {
      cancelSignal.complete();
      client.close(force: true);
    });
    final authorization = 'Bearer $accessToken';
    Uri graph(String path) =>
        Uri.parse('${endpoints.instagramApiBaseUrl}/$path');
    final isExisting = containerId != null;
    var started = isExisting;
    try {
      if (cancel.isCancelled) {
        return _instagramFailure(
          isExisting ? reconcile : PublishOperationState.cancelled,
          'Local transfer stopped.',
        );
      }
      if (containerId == null) {
        started = true;
        final created = await instagramRequest(
          client,
          'POST',
          graph('$accountId/media'),
          requestTimeout,
          authorization: authorization,
          json: {
            'media_type': 'REELS',
            'upload_type': 'resumable',
            'caption': caption,
            'thumb_offset': ?options.thumbnailOffsetMs,
            'is_ai_generated': ?options.isAiGenerated,
          },
        );
        if (!created.ok) {
          return _instagramHttpFailure(
            created,
            uncertain: created.status >= 500,
          );
        }
        final id = created.data['id'];
        if (!_instagramId(id)) {
          return _instagramFailure(
            reconcile,
            'Instagram did not return a container ID.',
          );
        }
        containerId = id as String;
        record(
          PublishTransferEvent(
            PublishOperationState.uploading,
            containerId: containerId,
          ),
        );
        final expected = Uri.parse(
          '${endpoints.instagramUploadBaseUrl}/$containerId',
        );
        final provided = Uri.tryParse(created.data['uri']?.toString() ?? '');
        if (provided != expected) {
          return _instagramFailure(
            reconcile,
            'Instagram returned an unexpected upload address.',
          );
        }
        if (cancel.isCancelled) {
          return _instagramFailure(reconcile, 'Local transfer stopped.');
        }
        final uploaded = await instagramRequest(
          client,
          'POST',
          expected,
          requestTimeout,
          authorization: 'OAuth $accessToken',
          file: file,
          size: size,
        );
        if (!uploaded.ok) {
          return _instagramHttpFailure(uploaded, uncertain: true);
        }
        if (uploaded.data['success'] != true) {
          return _instagramFailure(
            reconcile,
            'Instagram did not acknowledge the upload.',
          );
        }
        record(
          PublishTransferEvent(PublishOperationState.processing, bytes: size),
        );
      }
      final statusUrl = graph(containerId)
          .replace(queryParameters: {'fields': 'status_code'});
      var status = await instagramRequest(
        client,
        'GET',
        statusUrl,
        requestTimeout,
        authorization: authorization,
      );
      // Only status reads are automatically retried. Never shorten Retry-After.
      for (var attempt = 0; attempt < 2 && status.transient; attempt++) {
        final delay = publishRetryDelay(status.retryAfter, attempt);
        if (delay > const Duration(seconds: 20)) break;
        await Future.any([Future<void>.delayed(delay), cancelSignal.future]);
        if (cancel.isCancelled) break;
        status = await instagramRequest(
          client,
          'GET',
          statusUrl,
          requestTimeout,
          authorization: authorization,
        );
      }
      if (cancel.isCancelled) {
        return _instagramFailure(reconcile, 'Local transfer stopped.');
      }
      if (!status.ok) return _instagramHttpFailure(status, uncertain: true);
      switch (status.data['status_code']) {
        case 'PUBLISHED':
          return _instagramFailure(
            reconcile,
            'Instagram confirms publication, but did not return the media ID. Do not send again.',
          );
        case 'ERROR':
        case 'EXPIRED':
          return _instagramFailure(
            publishRequested ? reconcile : PublishOperationState.failed,
            status.data['status_code'] == 'EXPIRED'
                ? 'The Instagram container expired.'
                : 'Instagram could not process the container.',
          );
        case 'IN_PROGRESS':
          return _instagramFailure(
            publishRequested ? reconcile : PublishOperationState.processing,
            'Instagram is still processing the container. Check again in one minute.',
          );
        case 'FINISHED':
          if (publishRequested) {
            return _instagramFailure(
              reconcile,
              'The previous publish request is unresolved. Check again before taking further action.',
            );
          }
          record(
            PublishTransferEvent(
              PublishOperationState.readyToPublish,
              bytes: size,
            ),
          );
        default:
          return _instagramFailure(
            reconcile,
            'Unknown Instagram container status.',
          );
      }
      if (cancel.isCancelled) {
        return _instagramFailure(reconcile, 'Local transfer stopped.');
      }
      // Persist the outbound intent before POST so a crash cannot replay it.
      record(const PublishTransferEvent(PublishOperationState.publishing));
      if (cancel.isCancelled) {
        return _instagramFailure(reconcile, 'Local transfer stopped.');
      }
      final published = await instagramRequest(
        client,
        'POST',
        graph('$accountId/media_publish'),
        requestTimeout,
        authorization: authorization,
        json: {'creation_id': containerId},
      );
      if (!published.ok) {
        return _instagramHttpFailure(published, uncertain: true);
      }
      final id = published.data['id'];
      if (!_instagramId(id)) {
        return _instagramFailure(
          reconcile,
          'Instagram did not return the published media ID.',
        );
      }
      record(
        PublishTransferEvent(
          PublishOperationState.published,
          remoteId: id as String,
        ),
      );
      String? permalink;
      try {
        final media = await instagramRequest(
          client,
          'GET',
          graph(id).replace(queryParameters: {'fields': 'permalink'}),
          requestTimeout,
          authorization: authorization,
        );
        final value = Uri.tryParse(media.data['permalink']?.toString() ?? '');
        if (media.ok &&
            value != null &&
            value.scheme == 'https' &&
            const {'www.instagram.com', 'instagram.com'}.contains(value.host) &&
            !value.hasPort &&
            value.userInfo.isEmpty &&
            !value.hasQuery &&
            !value.hasFragment &&
            RegExp(r'^/(reel|p)/[A-Za-z0-9_-]+/?$').hasMatch(value.path)) {
          permalink = value.toString();
          record(
            PublishTransferEvent(
              PublishOperationState.published,
              permalink: permalink,
            ),
          );
        }
      } on Exception {
        // A confirmed media ID remains authoritative if permalink lookup fails.
      }
      return PlatformUploadResult(
        success: true,
        remoteVideoId: id,
        remoteUrl: permalink,
        operationState: PublishOperationState.published,
      );
    } on Exception {
      return _instagramFailure(
        started ? reconcile : PublishOperationState.failed,
        cancel.isCancelled
            ? 'Local transfer stopped.'
            : 'Instagram request interrupted.',
      );
    } finally {
      client.close(force: true);
    }
  }
}

bool _instagramId(Object? value) =>
    value is String && RegExp(r'^\d{1,32}$').hasMatch(value);

PlatformUploadResult _instagramFailure(
  PublishOperationState state,
  String error, {
  int? http,
  String? retryAfter,
}) => PlatformUploadResult(
  success: false,
  errorMessage: error,
  httpStatusCode: http,
  retryAfter: retryAfter,
  operationState: state,
);

PlatformUploadResult _instagramHttpFailure(
  InstagramHttpResponse response, {
  required bool uncertain,
}) {
  final state = response.needsAuthorization
      ? PublishOperationState.authorizationRequired
      : uncertain
      ? PublishOperationState.reconciliationRequired
      : PublishOperationState.failed;
  final retryAfter = response.transient && response.retryAfter != null
      ? ' Wait at least ${publishRetryDelay(response.retryAfter, 0).inSeconds} seconds before checking again.'
      : '';
  return _instagramFailure(
    state,
    'Instagram HTTP ${response.status}.$retryAfter',
    http: response.status,
    retryAfter: response.retryAfter,
  );
}

extension InstagramPublishingQuota on OfficialPlatformApiClients {
  /// Reads `GET /<IG_ID>/content_publishing_limit` (100 API posts per moving
  /// 24 hours). Read-only and safe to repeat.
  Future<({int? used, int? total, bool authorization, String? error})>
  instagramPublishingQuota({
    required String accessToken,
    required String accountId,
  }) async {
    if (!_instagramId(accountId)) {
      return (used: null, total: null, authorization: false, error: 'Invalid Instagram identifier.');
    }
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final response = await instagramRequest(
        client,
        'GET',
        Uri.parse(
          '${endpoints.instagramApiBaseUrl}/$accountId/content_publishing_limit',
        ).replace(queryParameters: {'fields': 'quota_usage,config'}),
        requestTimeout,
        authorization: 'Bearer $accessToken',
      );
      if (!response.ok) {
        return (
          used: null,
          total: null,
          authorization: response.needsAuthorization,
          error: 'Instagram HTTP ${response.status}.',
        );
      }
      final entry = switch (response.data['data']) {
        [final Map<String, dynamic> first, ...] => first,
        _ => null,
      };
      final config = entry?['config'];
      return (
        used: entry?['quota_usage'] as int?,
        total: config is Map ? config['quota_total'] as int? : null,
        authorization: false,
        error: entry == null ? 'Instagram did not return the publishing limit.' : null,
      );
    } on Exception {
      return (used: null, total: null, authorization: false, error: 'Instagram publishing limit is unavailable.');
    } finally {
      client.close(force: true);
    }
  }
}
