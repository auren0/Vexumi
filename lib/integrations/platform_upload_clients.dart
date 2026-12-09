import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../ai/ai_models.dart';
import '../ai/secure_credentials_service.dart';
import 'instagram_http.dart';
import 'platform_integrations_service.dart';
import 'verified_publish_media.dart';

part 'youtube_publish_client.dart';
part 'tiktok_publish_client.dart';
part 'instagram_publish_client.dart';

/// Configurable official endpoints for Twitch, YouTube, and TikTok.
/// Defaults strictly to official production APIs; overridable in tests for
/// local mock-server verification.
class PlatformEndpointsConfig {
  const PlatformEndpointsConfig({
    this.twitchAuthorizeUrl = 'https://id.twitch.tv/oauth2/authorize',
    this.twitchTokenUrl = 'https://id.twitch.tv/oauth2/token',
    this.twitchValidateUrl = 'https://id.twitch.tv/oauth2/validate',
    this.twitchRevokeUrl = 'https://id.twitch.tv/oauth2/revoke',
    this.twitchHelixBaseUrl = 'https://api.twitch.tv/helix',
    this.googleAuthorizeUrl = 'https://accounts.google.com/o/oauth2/v2/auth',
    this.googleTokenUrl = 'https://oauth2.googleapis.com/token',
    this.googleRevokeUrl = 'https://oauth2.googleapis.com/revoke',
    this.youtubeThumbnailUploadUrl = 'https://www.googleapis.com/upload/youtube/v3/thumbnails/set',
    this.youtubeApiBaseUrl = 'https://www.googleapis.com/youtube/v3',
    this.youtubeResumableUploadUrl =
        'https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status',
    this.tiktokAuthorizeUrl = 'https://www.tiktok.com/v2/auth/authorize/',
    this.tiktokTokenUrl = 'https://open.tiktokapis.com/v2/oauth/token/',
    this.tiktokRevokeUrl = 'https://open.tiktokapis.com/v2/oauth/revoke/',
    this.tiktokApiBaseUrl = 'https://open.tiktokapis.com/v2',
    this.instagramApiBaseUrl = 'https://graph.facebook.com/v27.0',
    this.instagramUploadBaseUrl = 'https://rupload.facebook.com/ig-api-upload/v27.0',
  });

  final String twitchAuthorizeUrl;
  final String twitchTokenUrl;
  final String twitchValidateUrl;
  final String twitchRevokeUrl;
  final String twitchHelixBaseUrl;

  final String googleAuthorizeUrl;
  final String googleTokenUrl;
  final String googleRevokeUrl;
  final String youtubeApiBaseUrl;
  final String youtubeThumbnailUploadUrl;
  final String youtubeResumableUploadUrl;

  final String tiktokAuthorizeUrl;
  final String tiktokTokenUrl;
  final String tiktokRevokeUrl;
  final String tiktokApiBaseUrl;
  final String instagramApiBaseUrl;
  final String instagramUploadBaseUrl;
}

/// Verified parameters of a rendered MP4 file inspected prior to upload.
class VerifiedExportArtifact {
  const VerifiedExportArtifact({
    required this.filePath,
    required this.fileSizeBytes,
    required this.width,
    required this.height,
    required this.durationUs,
    required this.videoCodec,
    required this.audioCodec,
    required this.containerValid,
    required this.idempotencyKey,
    this.media,
    this.validationWarnings = const [],
    this.validationErrors = const [],
  });

  final String filePath;
  final int fileSizeBytes;
  final int width;
  final int height;
  final int durationUs;
  final String videoCodec;
  final String audioCodec;
  final bool containerValid;
  final String idempotencyKey;
  final VerifiedPublishMedia? media;
  final List<String> validationWarnings;
  final List<String> validationErrors;

  bool get isValid => containerValid && validationErrors.isEmpty;

  double get fileSizeMb => fileSizeBytes / (1024.0 * 1024.0);
  double get durationSec => durationUs / 1000000.0;
}

/// Result of a real YouTube or TikTok upload operation.
class PlatformUploadResult {
  const PlatformUploadResult({
    required this.success,
    this.remoteVideoId,
    this.remoteUrl,
    this.resumableSessionUri,
    this.tiktokPublishId,
    this.httpStatusCode,
    this.errorMessage,
    this.canSafeRetry = false,
    this.operationState,
    this.warning,
    this.retryAfter,
    this.remotePrivacyStatus,
    this.remotePublishAt,
  });

  final bool success;
  final String? remoteVideoId;
  final String? remoteUrl;
  final String? resumableSessionUri;
  final String? tiktokPublishId;
  final int? httpStatusCode;
  final String? errorMessage;
  final bool canSafeRetry;
  final PublishOperationState? operationState;
  final String? warning;

  /// Raw `Retry-After` header of the final HTTP response, if any.
  final String? retryAfter;

  /// YouTube `status.privacyStatus` and `status.publishAt` from a status read.
  final String? remotePrivacyStatus;
  final DateTime? remotePublishAt;
}

/// Token exchange / refresh response from an OAuth 2.0 token endpoint.
class OAuthTokenBundle {
  const OAuthTokenBundle({
    required this.accessToken,
    this.refreshToken,
    this.expiresAtIso,
    this.scopes = const [],
  });

  final String accessToken;
  final String? refreshToken;
  final String? expiresAtIso;
  final List<String> scopes;

  bool get isExpired {
    if (expiresAtIso == null || expiresAtIso!.isEmpty) return false;
    final dt = DateTime.tryParse(expiresAtIso!);
    if (dt == null) return false;
    return DateTime.now().toUtc().isAfter(dt.subtract(const Duration(seconds: 30)));
  }
}

/// Low-level HTTP helpers for official Twitch, YouTube, and TikTok APIs.
class OfficialPlatformApiClients {
  OfficialPlatformApiClients({
    required this.endpoints,
    required this.credentials,
    this.requestTimeout = const Duration(seconds: 20),
  });

  final PlatformEndpointsConfig endpoints;
  final SecureCredentialsService credentials;
  final Duration requestTimeout;

  String _formatHttpStatusError(
    String platformName,
    int statusCode,
    String responseBody,
    String? retryAfter, {
    required bool isRu,
  }) {
    final safeBody = credentials.redactSecrets(responseBody.trim());
    final snippet =
        safeBody.length > 220 ? '${safeBody.substring(0, 220)}…' : safeBody;
    if (statusCode == 401) {
      return isRu
          ? '$platformName: Токен доступа недействителен или истёк (HTTP 401). Повторно подключите аккаунт.'
          : '$platformName: Access token is invalid or expired (HTTP 401). Please reconnect your account.';
    }
    if (statusCode == 403) {
      return isRu
          ? '$platformName: Доступ запрещён или недостаточно разрешений OAuth / квоты (HTTP 403)${snippet.isEmpty ? "" : ": $snippet"}'
          : '$platformName: Access forbidden or missing OAuth scopes / quota (HTTP 403)${snippet.isEmpty ? "" : ": $snippet"}';
    }
    if (statusCode == 429) {
      final waitNote =
          (retryAfter != null && retryAfter.isNotEmpty) ? ' (Retry-After: $retryAfter)' : '';
      return isRu
          ? '$platformName: Превышен лимит запросов API (HTTP 429)$waitNote.'
          : '$platformName: API rate limit exceeded (HTTP 429)$waitNote.';
    }
    return '$platformName HTTP $statusCode${snippet.isEmpty ? "" : ": $snippet"}';
  }

  /// Exchanges an OAuth 2.0 Authorization Code (+ PKCE `code_verifier`) for an
  /// access token and optional refresh token.
  Future<({OAuthTokenBundle? bundle, String? error})> exchangeAuthorizationCode({
    required String tokenEndpointUrl,
    required Map<String, String> formFields,
    required String platformLabel,
    required bool isRu,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final req =
          await client.postUrl(Uri.parse(tokenEndpointUrl)).timeout(requestTimeout);
      req.followRedirects = false;
      req.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
      final encoded = formFields.entries
          .map((e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
          .join('&');
      req.add(utf8.encode(encoded));
      final resp = await req.close().timeout(requestTimeout);
      final body = await resp.transform(utf8.decoder).join().timeout(requestTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return (
          bundle: null,
          error: _formatHttpStatusError(
            platformLabel,
            resp.statusCode,
            '',
            resp.headers.value('retry-after'),
            isRu: isRu,
          ),
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        return (
          bundle: null,
          error: '$platformLabel: Invalid token JSON response',
        );
      }
      // TikTok wraps token data or returns top-level fields
      final dataMap = (decoded['data'] is Map<String, dynamic>)
          ? decoded['data'] as Map<String, dynamic>
          : decoded;
      final accessToken = (dataMap['access_token'] ?? '').toString().trim();
      if (accessToken.isEmpty) {
        return (bundle: null, error: '$platformLabel: authorization failed');
      }
      final refreshToken = dataMap['refresh_token']?.toString();
      final expiresInSec = (dataMap['expires_in'] as num?)?.toInt();
      final expiresAtIso = expiresInSec != null
          ? DateTime.now()
              .toUtc()
              .add(Duration(seconds: expiresInSec))
              .toIso8601String()
          : null;
      final rawScope = dataMap['scope'];
      final scopes = <String>[];
      if (rawScope is List) {
        scopes.addAll(rawScope.map((e) => e.toString()));
      } else if (rawScope is String && rawScope.isNotEmpty) {
        scopes.addAll(rawScope.split(RegExp(r'[\s,]+')).where((s) => s.isNotEmpty));
      }
      return (
        bundle: OAuthTokenBundle(
          accessToken: accessToken,
          refreshToken: refreshToken,
          expiresAtIso: expiresAtIso,
          scopes: scopes,
        ),
        error: null,
      );
    } catch (e) {
      return (
        bundle: null,
        error: '$platformLabel: token exchange failed',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Revokes an OAuth token at the provider's official revocation endpoint.
  Future<void> revokeToken({
    required String revokeUrl,
    required Map<String, String> formFields,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client
          .postUrl(Uri.parse(revokeUrl))
          .timeout(const Duration(seconds: 6));
      req.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
      final encoded = formFields.entries
          .map((e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
          .join('&');
      req.add(utf8.encode(encoded));
      final resp = await req.close().timeout(const Duration(seconds: 6));
      await resp.drain<void>();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  /// Verifies a Twitch OAuth token against `GET /oauth2/validate` and
  /// `GET /helix/users`. Never fabricates a connection if the API rejects or
  /// fails to respond.
  Future<
      ({
        bool connected,
        String? username,
        String? userId,
        List<String> scopes,
        String? expiresAtIso,
        String? error,
      })> verifyTwitchAccount({
    required String clientId,
    required String accessToken,
    required bool isRu,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      List<String> scopes = const [];
      String? expiresAtIso;
      String? validatedLogin;
      String? validatedUserId;

      // 1. Validate token via Twitch OAuth validate endpoint
      final valReq = await client
          .getUrl(Uri.parse(endpoints.twitchValidateUrl))
          .timeout(requestTimeout);
      valReq.headers.set('Authorization', 'OAuth $accessToken');
      final valResp = await valReq.close().timeout(requestTimeout);
      final valBody =
          await valResp.transform(utf8.decoder).join().timeout(requestTimeout);
      if (valResp.statusCode == 401 ||
          valResp.statusCode == 403 ||
          valResp.statusCode == 429) {
        return (
          connected: false,
          username: null,
          userId: null,
          scopes: const <String>[],
          expiresAtIso: null,
          error: _formatHttpStatusError(
            'Twitch OAuth',
            valResp.statusCode,
            valBody,
            valResp.headers.value('retry-after'),
            isRu: isRu,
          ),
        );
      }
      if (valResp.statusCode >= 200 && valResp.statusCode < 300) {
        final valJson = jsonDecode(valBody);
        if (valJson is Map<String, dynamic>) {
          validatedLogin = valJson['login']?.toString();
          validatedUserId = valJson['user_id']?.toString();
          final expSec = (valJson['expires_in'] as num?)?.toInt();
          if (expSec != null && expSec > 0) {
            expiresAtIso = DateTime.now()
                .toUtc()
                .add(Duration(seconds: expSec))
                .toIso8601String();
          }
          final rawScopes = valJson['scopes'];
          if (rawScopes is List) {
            scopes = rawScopes.map((e) => e.toString()).toList();
          }
        }
      }

      // 2. Fetch Helix user profile
      final req = await client
          .getUrl(Uri.parse('${endpoints.twitchHelixBaseUrl}/users'))
          .timeout(requestTimeout);
      req.headers.set('Client-Id', clientId);
      req.headers.set('Authorization', 'Bearer $accessToken');
      final resp = await req.close().timeout(requestTimeout);
      final body =
          await resp.transform(utf8.decoder).join().timeout(requestTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return (
          connected: false,
          username: null,
          userId: null,
          scopes: scopes,
          expiresAtIso: expiresAtIso,
          error: _formatHttpStatusError(
            'Twitch Helix API',
            resp.statusCode,
            body,
            resp.headers.value('retry-after'),
            isRu: isRu,
          ),
        );
      }

      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['data'] is List) {
        final list = decoded['data'] as List;
        if (list.isNotEmpty && list.first is Map<String, dynamic>) {
          final first = list.first as Map<String, dynamic>;
          final username = first['display_name']?.toString() ??
              first['login']?.toString() ??
              validatedLogin;
          final userId = first['id']?.toString() ?? validatedUserId;
          if (username != null &&
              username.isNotEmpty &&
              userId != null &&
              userId.isNotEmpty) {
            return (
              connected: true,
              username: username,
              userId: userId,
              scopes: scopes,
              expiresAtIso: expiresAtIso,
              error: null,
            );
          }
        }
      }
      return (
        connected: false,
        username: null,
        userId: null,
        scopes: scopes,
        expiresAtIso: expiresAtIso,
        error: isRu
            ? 'Twitch API не вернул профиль пользователя.'
            : 'Twitch API returned no user profile.',
      );
    } catch (e) {
      return (
        connected: false,
        username: null,
        userId: null,
        scopes: const <String>[],
        expiresAtIso: null,
        error: credentials.redactSecrets(
          isRu
              ? 'Не удалось проверить подключение к Twitch API: $e'
              : 'Could not verify Twitch API connection: $e',
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Verifies a YouTube OAuth token against `GET /youtube/v3/channels?part=snippet&mine=true`.
  Future<({bool connected, String? channelTitle, String? channelId, String? error})>
      verifyYouTubeAccount({
    required String accessToken,
    required bool isRu,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final url =
          '${endpoints.youtubeApiBaseUrl}/channels?part=snippet&mine=true';
      final req = await client.getUrl(Uri.parse(url)).timeout(requestTimeout);
      req.headers.set('Authorization', 'Bearer $accessToken');
      final resp = await req.close().timeout(requestTimeout);
      final body =
          await resp.transform(utf8.decoder).join().timeout(requestTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return (
          connected: false,
          channelTitle: null,
          channelId: null,
          error: _formatHttpStatusError(
            'YouTube Data API v3',
            resp.statusCode,
            body,
            resp.headers.value('retry-after'),
            isRu: isRu,
          ),
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['items'] is List) {
        final items = decoded['items'] as List;
        if (items.isNotEmpty && items.first is Map<String, dynamic>) {
          final first = items.first as Map<String, dynamic>;
          final id = first['id']?.toString();
          final snippet = first['snippet'];
          final title = snippet is Map ? snippet['title']?.toString() : null;
          return (
            connected: true,
            channelTitle: (title != null && title.isNotEmpty)
                ? title
                : (id ?? 'YouTube Channel'),
            channelId: id,
            error: null,
          );
        }
      }
      return (
        connected: false,
        channelTitle: null,
        channelId: null,
        error: isRu
            ? 'У аккаунта Google не найден активный канал YouTube.'
            : 'No active YouTube channel found for this Google account.',
      );
    } catch (e) {
      return (
        connected: false,
        channelTitle: null,
        channelId: null,
        error: credentials.redactSecrets(
          isRu
              ? 'Не удалось проверить подключение к YouTube Data API v3: $e'
              : 'Could not verify YouTube Data API v3 connection: $e',
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Verifies a TikTok OAuth token against `GET /v2/user/info/?fields=open_id,union_id,display_name`.
  Future<({bool connected, String? displayName, String? openId, String? error})>
      verifyTikTokAccount({
    required String accessToken,
    required bool isRu,
  }) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final url =
          '${endpoints.tiktokApiBaseUrl}/user/info/?fields=open_id,union_id,display_name';
      final req = await client.getUrl(Uri.parse(url)).timeout(requestTimeout);
      req.headers.set('Authorization', 'Bearer $accessToken');
      final resp = await req.close().timeout(requestTimeout);
      final body =
          await resp.transform(utf8.decoder).join().timeout(requestTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return (
          connected: false,
          displayName: null,
          openId: null,
          error: _formatHttpStatusError(
            'TikTok API v2',
            resp.statusCode,
            body,
            resp.headers.value('retry-after'),
            isRu: isRu,
          ),
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final errObj = decoded['error'];
        if (errObj is Map &&
            errObj['code'] != null &&
            errObj['code'] != 'ok' &&
            errObj['code'] != 0) {
          final msg = errObj['message'] ?? errObj['code'];
          return (
            connected: false,
            displayName: null,
            openId: null,
            error: credentials.redactSecrets('TikTok API: $msg'),
          );
        }
        final data = decoded['data'];
        final user = data is Map ? data['user'] : null;
        if (user is Map) {
          final name = user['display_name']?.toString() ??
              user['open_id']?.toString();
          final openId = user['open_id']?.toString();
          if (name != null && name.isNotEmpty) {
            return (
              connected: true,
              displayName: name,
              openId: openId,
              error: null,
            );
          }
        }
      }
      return (
        connected: false,
        displayName: null,
        openId: null,
        error: isRu
            ? 'TikTok API не вернул данные пользователя (проверьте scope user.info.basic).'
            : 'TikTok API returned no user profile (check user.info.basic scope).',
      );
    } catch (e) {
      return (
        connected: false,
        displayName: null,
        openId: null,
        error: credentials.redactSecrets(
          isRu
              ? 'Не удалось проверить подключение к TikTok API: $e'
              : 'Could not verify TikTok API connection: $e',
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Uploads a verified MP4 file to YouTube using the official YouTube Data
  /// API v3 Resumable Upload protocol (`uploadType=resumable`).
  ///
  /// If [existingResumableSessionUri] is provided (for safe retry after a
  /// network drop), queries the server for the last committed byte offset via
  /// `Content-Range: bytes */<total>` (`308 Resume Incomplete`) and resumes
  /// uploading from that exact offset without creating a duplicate video.
  Map<String, dynamic>? _tryDecodeMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }
}
