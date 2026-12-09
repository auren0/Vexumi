part of 'platform_upload_clients.dart';

typedef _TikTokStatus = ({
  PlatformUploadResult result,
  int? bytes,
  String? rawState,
});

extension TikTokPublishClient on OfficialPlatformApiClients {
  Future<({TikTokCreatorInfo? creator, String? error})> queryTikTokCreator(
    String token,
  ) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      return await _creator(client, token);
    } on Exception {
      return (
        creator: null,
        error: 'TikTok creator information is unavailable.',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<({TikTokCreatorInfo? creator, String? error})> _creator(
    HttpClient client,
    String token,
  ) async {
    final response = await _tiktokPost(client, token, 'creator_info/query', {});
    final data = _tiktokData(response);
    if (data == null) return (creator: null, error: _tiktokError(response));
    final duration = data['max_video_post_duration_sec'];
    final privacy = data['privacy_level_options'];
    return (
      error: null,
      creator: TikTokCreatorInfo(
        username: data['creator_username'] as String? ?? '',
        nickname: data['creator_nickname'] as String? ?? '',
        privacyOptions: privacy is List
            ? List.unmodifiable(privacy.whereType<String>())
            : const [],
        maxDurationSeconds: duration is int ? duration : 0,
        commentDisabled: data['comment_disabled'] != false,
        duetDisabled: data['duet_disabled'] != false,
        stitchDisabled: data['stitch_disabled'] != false,
      ),
    );
  }

  Future<PlatformUploadResult> uploadToTikTokContentPostingApi({
    required String accessToken,
    required File videoFile,
    required PublishMetadataDraft draft,
    required void Function(double progress, String statusText) onProgress,
    String? existingPublishId,
    String? existingUploadUrl,
    AiCancellationToken? cancelToken,
    PublishOperation operation = PublishOperation.tiktokDirectPost,
    TikTokPostOptions? options,
    int? durationUs,
    int statusChecks = 1,
    void Function(PublishTransferEvent)? record,
    required bool isRu,
  }) async {
    final total = await videoFile.length();
    final chunks = TikTokUploadChunks(total);
    final client = HttpClient()..connectionTimeout = requestTimeout;
    final endpoint = Uri.parse(endpoints.tiktokApiBaseUrl);
    cancelToken?.onCancel(() => client.close(force: true));
    var id = existingPublishId;
    var uploadUrl = existingUploadUrl;
    var offset = 0;
    var initializing = false;

    PlatformUploadResult failure(
      String message, {
      int? code,
      bool retry = false,
      PublishOperationState state = PublishOperationState.failed,
      String? retryAfter,
    }) => PlatformUploadResult(
      success: false,
      tiktokPublishId: id,
      httpStatusCode: code,
      retryAfter: retryAfter,
      canSafeRetry: retry,
      operationState: state,
      errorMessage: message,
    );

    try {
      if (id != null) {
        final status = await _tiktokStatus(client, accessToken, id);
        if (status.rawState != 'PROCESSING_UPLOAD' ||
            status.bytes == null ||
            uploadUrl == null) {
          return status.result;
        }
        offset = status.bytes!;
        if (offset < 0 ||
            offset > total ||
            (offset < total && offset % chunks.chunkSize != 0)) {
          return failure(
            'TikTok returned an inconsistent upload offset.',
            state: PublishOperationState.reconciliationRequired,
          );
        }
        if (offset == total) return status.result;
      } else {
        TikTokCreatorInfo? creator;
        if (operation == PublishOperation.tiktokDirectPost) {
          final info = await _creator(client, accessToken);
          creator = info.creator;
          if (creator == null) return failure(info.error!);
          if (options == null) {
            return failure('Explicit TikTok privacy and consent are required.');
          }
          if (!options.consent ||
              creator.username.isEmpty ||
              creator.nickname.isEmpty ||
              creator.username != options.creator.username ||
              creator.nickname != options.creator.nickname ||
              !creator.privacyOptions.contains(options.privacy) ||
              creator.maxDurationSeconds <= 0 ||
              durationUs == null ||
              durationUs > creator.maxDurationSeconds * 1000000 ||
              (options.comments && creator.commentDisabled) ||
              (options.duet && creator.duetDisabled) ||
              (options.stitch && creator.stitchDisabled) ||
              (options.brandedContent && options.privacy == 'SELF_ONLY')) {
            return failure(
              'TikTok creator permissions changed or the file exceeds the creator limit. Review the post again.',
              state: PublishOperationState.validationRequired,
            );
          }
        }
        if (cancelToken?.isCancelled == true) {
          return failure(
            'Local transfer stopped.',
            state: PublishOperationState.cancelled,
          );
        }
        final direct = operation == PublishOperation.tiktokDirectPost;
        initializing = true;
        final init = await _tiktokPost(
          client,
          accessToken,
          direct ? 'video/init' : 'inbox/video/init',
          {
            if (direct)
              'post_info': {
                'title': [
                  draft.title,
                  draft.hashtags.join(' '),
                ].where((value) => value.isNotEmpty).join(' '),
                'privacy_level': options?.privacy ?? 'SELF_ONLY',
                'disable_comment': !(options?.comments ?? false),
                'disable_duet': !(options?.duet ?? false),
                'disable_stitch': !(options?.stitch ?? false),
                'brand_organic_toggle': options?.ownBrand ?? false,
                'brand_content_toggle': options?.brandedContent ?? false,
              },
            'source_info': {
              'source': 'FILE_UPLOAD',
              'video_size': total,
              'chunk_size': chunks.chunkSize,
              'total_chunk_count': chunks.count,
            },
          },
        );
        final data = _tiktokData(init);
        if (data == null) {
          return failure(
            _tiktokError(init),
            code: init.code,
            retryAfter: init.retryAfter,
            state: init.code >= 500
                ? PublishOperationState.reconciliationRequired
                : init.code == 401 || init.code == 403
                ? PublishOperationState.authorizationRequired
                : PublishOperationState.failed,
          );
        }
        id = _safeRemoteId(data['publish_id']);
        uploadUrl = data['upload_url'] as String?;
        if (id == null ||
            uploadUrl == null ||
            !_trustedTransferUri(endpoint, uploadUrl, google: false)) {
          return failure(
            'TikTok did not confirm an upload task.',
            state: PublishOperationState.reconciliationRequired,
          );
        }
        record?.call(
          PublishTransferEvent(
            PublishOperationState.uploading,
            bytes: 0,
            remoteId: id,
            sessionUrl: uploadUrl,
          ),
        );
      }
      if (!_trustedTransferUri(endpoint, uploadUrl, google: false)) {
        return failure(
          'TikTok upload URL is unavailable.',
          retry: true,
          state: PublishOperationState.reconciliationRequired,
        );
      }

      var retries = 0;
      while (offset < total && cancelToken?.isCancelled != true) {
        final end = chunks.endOf(offset ~/ chunks.chunkSize);
        final request = await client
            .putUrl(Uri.parse(uploadUrl))
            .timeout(requestTimeout);
        request.followRedirects = false;
        request.headers.contentType = ContentType('video', 'mp4');
        request.headers.set('Content-Range', 'bytes $offset-${end - 1}/$total');
        request.contentLength = end - offset;
        await request
            .addStream(videoFile.openRead(offset, end))
            .timeout(requestTimeout);
        final response = await _uploadResponse(request, requestTimeout);
        if (response.code != (end == total ? 201 : 206)) {
          if (_retryableHttp(response.code) &&
              retries < 2 &&
              await _uploadBackoff(
                response.retryAfter,
                retries++,
                cancelToken,
              )) {
            final status = await _tiktokStatus(client, accessToken, id);
            if (status.rawState != 'PROCESSING_UPLOAD') return status.result;
            if (status.bytes == offset) continue;
            if (status.bytes != end) {
              return failure(
                'TikTok upload progress is uncertain.',
                retry: true,
                state: PublishOperationState.reconciliationRequired,
              );
            }
          } else {
            return failure(
              'TikTok upload HTTP ${response.code}',
              code: response.code,
              retryAfter: response.retryAfter,
              retry: true,
              state: PublishOperationState.reconciliationRequired,
            );
          }
        }
        offset = end;
        retries = 0;
        record?.call(
          PublishTransferEvent(
            offset == total
                ? PublishOperationState.processing
                : PublishOperationState.uploading,
            bytes: offset,
            remoteId: id,
          ),
        );
        onProgress(offset / total, '$offset / $total bytes');
      }
      if (cancelToken?.isCancelled == true) {
        return failure(
          'Local transfer stopped. Check TikTok status.',
          retry: true,
          state: PublishOperationState.reconciliationRequired,
        );
      }
      for (var attempt = 0; ; attempt++) {
        final status = await _tiktokStatus(client, accessToken, id);
        if (attempt + 1 >= statusChecks ||
            status.result.operationState != PublishOperationState.processing ||
            !await _uploadBackoff(null, attempt, cancelToken)) {
          return status.result;
        }
      }
    } on Exception {
      return failure(
        'TikTok request interrupted.',
        retry: id != null,
        state: id != null || initializing
            ? PublishOperationState.reconciliationRequired
            : cancelToken?.isCancelled == true
            ? PublishOperationState.cancelled
            : PublishOperationState.failed,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<PlatformUploadResult> getTikTokPublicationStatus({
    required String token,
    required String publishId,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      return (await _tiktokStatus(client, token, publishId)).result;
    } on Exception {
      return PlatformUploadResult(
        success: false,
        tiktokPublishId: publishId,
        canSafeRetry: true,
        operationState: PublishOperationState.reconciliationRequired,
        errorMessage: 'TikTok status is unavailable.',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<_TikTokStatus> _tiktokStatus(
    HttpClient client,
    String token,
    String id,
  ) async {
    final response = await _tiktokPost(client, token, 'status/fetch', {
      'publish_id': id,
    });
    final data = _tiktokData(response);
    final status = data?['status'] as String?;
    final bytes = data?['uploaded_bytes'];
    final publicIds = data?['publicaly_available_post_id'];
    final publicId = publicIds is List && publicIds.isNotEmpty
        ? _safeRemoteId(publicIds.first.toString())
        : null;
    final state = switch (status) {
      'PUBLISH_COMPLETE' => PublishOperationState.published,
      'SEND_TO_USER_INBOX' => PublishOperationState.deliveredToPlatformDraft,
      'PROCESSING_UPLOAD' ||
      'PROCESSING_DOWNLOAD' => PublishOperationState.processing,
      'FAILED' => PublishOperationState.failed,
      _ => PublishOperationState.reconciliationRequired,
    };
    return (
      rawState: status,
      bytes: bytes is int ? bytes : null,
      result: PlatformUploadResult(
        success:
            state == PublishOperationState.published ||
            state == PublishOperationState.deliveredToPlatformDraft,
        operationState: state,
        tiktokPublishId: id,
        remoteVideoId: publicId,
        httpStatusCode: response.code,
        canSafeRetry:
            state == PublishOperationState.processing ||
            state == PublishOperationState.reconciliationRequired,
        errorMessage: data == null
            ? _tiktokError(response)
            : state == PublishOperationState.failed
            ? 'TikTok: ${_safeRemoteId(data['fail_reason']) ?? 'FAILED'}'
            : null,
      ),
    );
  }

  Future<_UploadResponse> _tiktokPost(
    HttpClient client,
    String token,
    String path,
    Map<String, Object?> data,
  ) async {
    final endpoint = Uri.parse(
      '${endpoints.tiktokApiBaseUrl}/post/publish/$path/',
    );
    final request = await client.postUrl(endpoint).timeout(requestTimeout);
    request.followRedirects = false;
    request.headers.set('Authorization', 'Bearer $token');
    _writeUploadJson(request, data);
    return _uploadResponse(request, requestTimeout);
  }

  Map? _tiktokData(_UploadResponse response) {
    if (response.code < 200 || response.code >= 300) return null;
    final json = _tryDecodeMap(response.body);
    final error = json?['error'];
    final data = json?['data'];
    return error is Map &&
            (error['code'] == 'ok' || error['code'] == 0) &&
            data is Map
        ? data
        : null;
  }

  String _tiktokError(_UploadResponse response) {
    final error = _tryDecodeMap(response.body)?['error'];
    final code = error is Map ? _safeRemoteId(error['code']) : null;
    return 'TikTok HTTP ${response.code}${code == null ? '' : ' ($code)'}';
  }
}
