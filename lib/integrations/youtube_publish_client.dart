part of 'platform_upload_clients.dart';

typedef _UploadResponse = ({
  int code,
  String body,
  String? range,
  String? location,
  String? retryAfter,
});

Future<_UploadResponse> _uploadResponse(
  HttpClientRequest request,
  Duration timeout,
) async {
  final response = await request.close().timeout(timeout);
  final body = await response.transform(utf8.decoder).join().timeout(timeout);
  return (
    code: response.statusCode,
    body: body,
    range: response.headers.value('range'),
    location: response.headers.value('location'),
    retryAfter: response.headers.value('retry-after'),
  );
}

void _writeUploadJson(HttpClientRequest request, Map<String, Object?> json) {
  final bytes = utf8.encode(jsonEncode(json));
  request.headers.contentType = ContentType.json;
  request.contentLength = bytes.length;
  request.add(bytes);
}

String? _safeRemoteId(Object? value) =>
    value is String && RegExp(r'^[a-zA-Z0-9_.~-]{1,200}$').hasMatch(value)
    ? value
    : null;

bool _trustedTransferUri(Uri configured, String url, {required bool google}) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      !uri.hasAuthority) {
    return false;
  }
  if (uri.origin == configured.origin) {
    return uri.scheme == 'https' ||
        const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
  }
  return uri.scheme == 'https' &&
      uri.port == 443 &&
      (google
          ? uri.host.endsWith('.googleapis.com')
          : uri.host.endsWith('.tiktokapis.com'));
}

bool _retryableHttp(int code) => code == 429 || code >= 500;

Future<bool> _uploadBackoff(
  String? header,
  int attempt,
  AiCancellationToken? cancel,
) async {
  final delay = publishRetryDelay(header, attempt);
  if (delay > const Duration(seconds: 45)) return false;
  final stop = Completer<void>();
  cancel?.onCancel(() {
    if (!stop.isCompleted) stop.complete();
  });
  await Future.any([Future<void>.delayed(delay), stop.future]);
  return cancel?.isCancelled != true;
}

extension YouTubePublishClient on OfficialPlatformApiClients {
  Future<PlatformUploadResult> uploadToYouTubeResumable({
    required String accessToken,
    required File videoFile,
    required PublishMetadataDraft draft,
    required void Function(double progress, String statusText) onProgress,
    String? existingResumableSessionUri,
    AiCancellationToken? cancelToken,
    int chunkSizeBytes = 256 * 1024,
    int automaticRetries = 0,
    bool inspectProcessing = false,
    Future<String?> Function()? refreshAccessToken,
    void Function(PublishTransferEvent)? record,
    required bool isRu,
  }) async {
    final total = await videoFile.length();
    if (total <= 0 ||
        chunkSizeBytes <= 0 ||
        chunkSizeBytes % (256 * 1024) != 0) {
      return const PlatformUploadResult(
        success: false,
        errorMessage: 'Invalid video or upload chunk size.',
      );
    }
    final endpoint = Uri.parse(endpoints.youtubeResumableUploadUrl);
    String? session = existingResumableSessionUri;
    final client = HttpClient()..connectionTimeout = requestTimeout;
    cancelToken?.onCancel(() => client.close(force: true));
    var token = accessToken;
    var refreshed = false;
    var offset = 0;
    var retries = 0;
    var checking = session != null;

    Future<bool> refresh(int code) async {
      if (code != 401 || refreshed || refreshAccessToken == null) return false;
      refreshed = true;
      final updated = await refreshAccessToken();
      if (updated == null) return false;
      token = updated;
      return true;
    }

    PlatformUploadResult result(
      String detail, {
      int? status,
      bool retry = false,
      PublishOperationState? state,
      String? retryAfter,
    }) => PlatformUploadResult(
      success: false,
      httpStatusCode: status,
      retryAfter: retryAfter,
      resumableSessionUri: session,
      errorMessage: detail,
      canSafeRetry: retry,
      operationState: state,
    );

    try {
      if (session == null) {
        if (draft.madeForKids == null || draft.containsSyntheticMedia == null) {
          return result(
            'YouTube audience and synthetic content declarations must be explicit.',
            state: PublishOperationState.validationRequired,
          );
        }
        for (var attempt = 0; ; attempt++) {
          if (cancelToken?.isCancelled == true) {
            return result(
              'Local transfer stopped.',
              state: PublishOperationState.cancelled,
            );
          }
          final response = await _youtubeStart(
            client,
            endpoint,
            token,
            total,
            draft,
          );
          if (await refresh(response.code)) continue;
          if (response.code < 200 || response.code >= 300) {
            if (_retryableHttp(response.code) &&
                attempt < automaticRetries &&
                await _uploadBackoff(response.retryAfter, attempt, cancelToken)) {
              continue;
            }
            return result(
              'YouTube HTTP ${response.code}',
              status: response.code,
              retry: _retryableHttp(response.code),
              retryAfter: response.retryAfter,
            );
          }
          session = response.location;
          if (session == null ||
              !_trustedTransferUri(endpoint, session, google: true)) {
            return result(
              'YouTube upload session could not be verified.',
              state: PublishOperationState.reconciliationRequired,
            );
          }
          record?.call(
            PublishTransferEvent(
              PublishOperationState.uploading,
              bytes: 0,
              sessionUrl: session,
            ),
          );
          break;
        }
      }
      if (!_trustedTransferUri(endpoint, session, google: true)) {
        return result(
          'Untrusted YouTube upload session.',
          state: PublishOperationState.reconciliationRequired,
        );
      }
      while (cancelToken?.isCancelled != true) {
        final end = checking
            ? offset
            : math.min(offset + chunkSizeBytes, total);
        _UploadResponse response;
        try {
          final request = await client
              .putUrl(Uri.parse(session))
              .timeout(requestTimeout);
          request.followRedirects = false;
          request.headers.set('Authorization', 'Bearer $token');
          request.headers.set(
            'Content-Range',
            checking ? 'bytes */$total' : 'bytes $offset-${end - 1}/$total',
          );
          request.contentLength = end - offset;
          if (!checking) {
            request.headers.contentType = ContentType('video', 'mp4');
            await request
                .addStream(videoFile.openRead(offset, end))
                .timeout(requestTimeout);
          }
          response = await _uploadResponse(request, requestTimeout);
        } on Exception {
          if (cancelToken?.isCancelled == true) break;
          if (retries < automaticRetries &&
              await _uploadBackoff(null, retries++, cancelToken)) {
            checking = true;
            continue;
          }
          return result(
            'YouTube transfer interrupted. Check the existing session.',
            retry: true,
            state: PublishOperationState.reconciliationRequired,
          );
        }
        if (response.code == 200 || response.code == 201) {
          final id = _safeRemoteId(_tryDecodeMap(response.body)?['id']);
          if (id == null) {
            return result(
              'YouTube did not confirm a video ID.',
              retry: true,
              state: PublishOperationState.reconciliationRequired,
            );
          }
          record?.call(
            PublishTransferEvent(
              PublishOperationState.processing,
              bytes: total,
              remoteId: id,
            ),
          );
          onProgress(
            1,
            isRu ? 'Файл передан YouTube.' : 'File delivered to YouTube.',
          );
          return inspectProcessing
              ? await getYouTubePublicationStatus(
                  accessToken: token,
                  videoId: id,
                  isRu: isRu,
                )
              : PlatformUploadResult(
                  success: true,
                  remoteVideoId: id,
                  remoteUrl: 'https://youtu.be/$id',
                  resumableSessionUri: session,
                  httpStatusCode: response.code,
                  operationState: PublishOperationState.processing,
                );
        }
        if (response.code == 308) {
          final range = response.range;
          final match = range == null
              ? null
              : RegExp(r'^bytes=0-(\d+)$').firstMatch(range.trim());
          final acknowledged = range == null
              ? 0
              : (int.tryParse(match?.group(1) ?? '') ?? -2) + 1;
          if (acknowledged < offset ||
              acknowledged > (checking ? total : end) ||
              acknowledged == total) {
            return result(
              'YouTube returned an inconsistent acknowledged byte range.',
              status: 308,
              retry: true,
              state: PublishOperationState.reconciliationRequired,
            );
          }
          if (!checking &&
              acknowledged == offset &&
              retries++ >= automaticRetries) {
            return result(
              'YouTube acknowledged no additional bytes.',
              status: 308,
              retry: true,
              state: PublishOperationState.reconciliationRequired,
            );
          }
          if (acknowledged > offset) retries = 0;
          offset = acknowledged;
          record?.call(
            PublishTransferEvent(
              PublishOperationState.uploading,
              bytes: offset,
            ),
          );
          onProgress(offset / total, '$offset / $total bytes');
          checking = false;
          continue;
        }
        if (await refresh(response.code)) {
          checking = true;
          continue;
        }
        if (response.code == 404 || response.code == 410) {
          return result(
            'YouTube upload session expired. Its final result needs reconciliation.',
            status: response.code,
            state: PublishOperationState.reconciliationRequired,
          );
        }
        final transient = _retryableHttp(response.code);
        if (transient &&
            retries < automaticRetries &&
            await _uploadBackoff(response.retryAfter, retries++, cancelToken)) {
          checking = true;
          continue;
        }
        if (cancelToken?.isCancelled == true) break;
        return result(
          'YouTube HTTP ${response.code}',
          status: response.code,
          retryAfter: response.retryAfter,
          retry: transient || response.code == 401,
          state: transient
              ? PublishOperationState.reconciliationRequired
              : response.code == 401 || response.code == 403
              ? PublishOperationState.authorizationRequired
              : PublishOperationState.failed,
        );
      }
      return result(
        isRu ? 'Локальная передача остановлена.' : 'Local transfer stopped.',
        retry: true,
        state: PublishOperationState.reconciliationRequired,
      );
    } on Exception {
      return result(
        'YouTube upload request interrupted.',
        retry: session != null,
        state: session == null && cancelToken?.isCancelled == true
            ? PublishOperationState.cancelled
            : PublishOperationState.reconciliationRequired,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<_UploadResponse> _youtubeStart(
    HttpClient client,
    Uri endpoint,
    String token,
    int total,
    PublishMetadataDraft draft,
  ) async {
    final tags = (draft.tags ?? draft.hashtags)
        .map((tag) => tag.replaceFirst(RegExp(r'^#+'), '').trim())
        .where((tag) => tag.isNotEmpty)
        .toList();
    final request = await client.postUrl(endpoint).timeout(requestTimeout);
    request.followRedirects = false;
    request.headers.set('Authorization', 'Bearer $token');
    request.headers.set('X-Upload-Content-Length', '$total');
    request.headers.set('X-Upload-Content-Type', 'video/mp4');
    _writeUploadJson(request, {
      'snippet': {
        'title': draft.title,
        'description': draft.tags == null
            ? draft.description
            : publishCaption(draft.description, draft.hashtags),
        'tags': tags,
        'categoryId': switch (draft.category) {
          'Gaming' => '20',
          'Entertainment' => '24',
          'Education' => '27',
          _ => '22',
        },
        if (draft.language case final language? when language.isNotEmpty)
          'defaultLanguage': language,
      },
      'status': {
        'privacyStatus': switch (draft.youtubePrivacy) {
          YouTubePrivacyStatus.publicVideo => 'public',
          YouTubePrivacyStatus.unlisted => 'unlisted',
          YouTubePrivacyStatus.privateVideo => 'private',
        },
        'selfDeclaredMadeForKids': ?draft.madeForKids,
        'containsSyntheticMedia': ?draft.containsSyntheticMedia,
        // YouTube publishes a private, never published video at this time.
        'publishAt': ?draft.publishAt?.toUtc().toIso8601String(),
      },
    });
    return _uploadResponse(request, requestTimeout);
  }

  Future<bool> uploadYouTubeThumbnail({
    required String accessToken,
    required String videoId,
    required File file,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final extension = file.path.split('.').last.toLowerCase();
      if (!const {'jpg', 'jpeg', 'png'}.contains(extension)) return false;
      final size = await file.length();
      if (size == 0 || size > 2 * 1024 * 1024) return false;
      final uri = Uri.parse(endpoints.youtubeThumbnailUploadUrl)
          .replace(queryParameters: {'videoId': videoId});
      final request = await client.postUrl(uri).timeout(requestTimeout);
      request.followRedirects = false;
      request.headers.set('Authorization', 'Bearer $accessToken');
      request.headers.contentType = ContentType(
        'image',
        extension == 'png' ? 'png' : 'jpeg',
      );
      request.contentLength = size;
      await request.addStream(file.openRead()).timeout(requestTimeout);
      final response = await _uploadResponse(request, requestTimeout);
      return response.code == 200 &&
          _tryDecodeMap(response.body)?['items'] is List;
    } on Exception {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<PlatformUploadResult> getYouTubePublicationStatus({
    required String accessToken,
    required String videoId,
    required bool isRu,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final uri = Uri.parse('${endpoints.youtubeApiBaseUrl}/videos').replace(
        queryParameters: {'id': videoId, 'part': 'status,processingDetails'},
      );
      final request = await client.getUrl(uri).timeout(requestTimeout);
      request.followRedirects = false;
      request.headers.set('Authorization', 'Bearer $accessToken');
      final res = await _uploadResponse(request, requestTimeout);
      final items = _tryDecodeMap(res.body)?['items'];
      final item = res.code == 200 && items is List && items.length == 1
          ? items.single
          : null;
      final status = item is Map && item['id'] == videoId
          ? item['status']
          : null;
      final processing = item is Map ? item['processingDetails'] : null;
      final upload = status is Map ? status['uploadStatus'] : null;
      final processingStatus = processing is Map
          ? processing['processingStatus']
          : null;
      final state = switch ((upload, processingStatus)) {
        ('processed', _) => PublishOperationState.published,
        ('failed' || 'rejected' || 'deleted', _) ||
        (_, 'failed' || 'terminated') => PublishOperationState.failed,
        ('uploaded', _) ||
        (_, 'processing' || 'succeeded') => PublishOperationState.processing,
        _ => PublishOperationState.reconciliationRequired,
      };
      return PlatformUploadResult(
        success: state == PublishOperationState.published,
        operationState: state,
        remoteVideoId: videoId,
        httpStatusCode: res.code,
        retryAfter: res.retryAfter,
        remotePrivacyStatus: status is Map
            ? status['privacyStatus'] as String?
            : null,
        remotePublishAt: status is Map
            ? DateTime.tryParse(status['publishAt'] as String? ?? '')?.toUtc()
            : null,
        canSafeRetry:
            state == PublishOperationState.processing ||
            state == PublishOperationState.reconciliationRequired,
        remoteUrl: state == PublishOperationState.published
            ? 'https://youtu.be/$videoId'
            : null,
        errorMessage: res.code != 200
            ? 'YouTube HTTP ${res.code}'
            : state == PublishOperationState.failed
            ? 'YouTube rejected or could not process the video.'
            : null,
      );
    } on Exception {
      return PlatformUploadResult(
        success: false,
        remoteVideoId: videoId,
        canSafeRetry: true,
        operationState: PublishOperationState.reconciliationRequired,
        errorMessage: 'YouTube status is unavailable.',
      );
    } finally {
      client.close(force: true);
    }
  }
}
