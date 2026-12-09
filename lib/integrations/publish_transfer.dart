import 'dart:io';

enum PublishOperation {
  youtubeVideo,
  tiktokDirectPost,
  tiktokInbox,
  instagramReels,
}

enum PublishOperationState {
  draft,
  validationRequired,
  ready,
  authorizationRequired,
  uploading,
  processing,
  deliveredToPlatformDraft,
  published,
  failed,
  cancelled,
  cancellationRequested,
  reconciliationRequired,
  configurationRequired,
  readyToPublish,
  publishing,
  creatingContainer,
}

class PublishTransferEvent {
  const PublishTransferEvent(
    this.state, {
    this.bytes,
    this.remoteId,
    this.sessionUrl,
    this.containerId,
    this.permalink,
  });
  final PublishOperationState state;
  final int? bytes;
  final String? remoteId;
  final String? sessionUrl;
  final String? containerId;
  final String? permalink;
}

class InstagramReelsOptions {
  const InstagramReelsOptions({this.thumbnailOffsetMs, this.isAiGenerated});

  final int? thumbnailOffsetMs;
  final bool? isAiGenerated;
}

Duration publishRetryDelay(String? retryAfter, int attempt, {DateTime? now}) {
  final delay = Duration(seconds: 1 << attempt.clamp(0, 5));
  if (retryAfter == null) return delay;
  final seconds = int.tryParse(retryAfter);
  Duration requested;
  if (seconds != null) {
    requested = Duration(seconds: seconds);
  } else {
    try {
      requested = HttpDate.parse(retryAfter).difference(now ?? DateTime.now());
    } on HttpException {
      return delay;
    }
  }
  return requested > delay ? requested : delay;
}

class TikTokCreatorInfo {
  const TikTokCreatorInfo({
    required this.username,
    required this.nickname,
    required this.privacyOptions,
    required this.maxDurationSeconds,
    required this.commentDisabled,
    required this.duetDisabled,
    required this.stitchDisabled,
  });
  final String username;
  final String nickname;
  final List<String> privacyOptions;
  final int maxDurationSeconds;
  final bool commentDisabled;
  final bool duetDisabled;
  final bool stitchDisabled;
}

class TikTokPostOptions {
  const TikTokPostOptions({
    required this.creator,
    required this.privacy,
    this.comments = false,
    this.duet = false,
    this.stitch = false,
    this.ownBrand = false,
    this.brandedContent = false,
    required this.consent,
  });
  final TikTokCreatorInfo creator;
  final String privacy;
  final bool comments;
  final bool duet;
  final bool stitch;
  final bool ownBrand;
  final bool brandedContent;
  final bool consent;
}

class TikTokUploadChunks {
  TikTokUploadChunks(this.size)
    : chunkSize = size < 10000000 ? size : 10000000 {
    if (size <= 0 || size > 4000000000) throw ArgumentError.value(size, 'size');
  }
  final int size;
  final int chunkSize;
  int get count => size ~/ chunkSize;
  int endOf(int index) => index == count - 1 ? size : (index + 1) * chunkSize;
}
