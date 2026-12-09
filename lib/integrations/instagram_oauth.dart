import 'dart:convert';
import 'dart:io';

import '../ai/secure_credentials_service.dart';
import 'instagram_http.dart';
import 'oauth_pkce_helper.dart';

enum InstagramAuthorization {
  configurationRequired,
  authorizationRequired,
  pending,
  ready,
  denied,
  stateMismatch,
  unavailable,
}

enum InstagramAccountIssue { insufficientPermissions, unsupportedAccount }

const instagramPublishScopes = {
  'instagram_basic',
  'instagram_content_publish',
  'pages_read_engagement',
};

class InstagramAccount {
  const InstagramAccount._(this.document);
  final Map<String, dynamic> document;
  String get id => document['account_id'] as String;
  String get accessToken => document['access_token'] as String;
  String get username => document['username'] as String;
  String get type => document['account_type'] as String;
  List<String> get scopes =>
      List<String>.unmodifiable(document['scopes'] as List);
  DateTime get expiresAt => DateTime.parse(document['expires_at'] as String);
  bool get expired => !expiresAt.isAfter(
    DateTime.now().toUtc().add(const Duration(seconds: 30)),
  );

  static InstagramAccount? parse(Map<String, dynamic> data) {
    final id = data['account_id'];
    if (id is! String ||
        !RegExp(r'^\d{1,32}$').hasMatch(id) ||
        data['page_id'] is! String ||
        !RegExp(r'^\d{1,32}$').hasMatch(data['page_id'] as String) ||
        data['page_can_publish'] != true ||
        !const {'BUSINESS', 'CREATOR'}.contains(data['account_type']) ||
        data['username'] is! String ||
        (data['username'] as String).trim().isEmpty ||
        data['access_token'] is! String ||
        !RegExp(r'^[!-~]{1,4096}$').hasMatch(data['access_token'] as String) ||
        data['expires_at'] is! String ||
        DateTime.tryParse(data['expires_at'] as String) == null ||
        data['scopes'] is! List ||
        !(data['scopes'] as List).every((scope) => scope is String) ||
        !instagramPublishScopes.every((data['scopes'] as List).contains)) {
      return null;
    }
    return InstagramAccount._(Map.unmodifiable(data));
  }
}

/// Desktop end of a hosted Facebook Login for Business flow.
class InstagramOAuth {
  InstagramOAuth(this.broker, this._vault, this._openBrowser);

  final Uri? broker;
  final SecureCredentialsService _vault;
  final Future<void> Function(Uri) _openBrowser;
  static const _key = 'instagram.oauth.account';
  static const _timeout = Duration(seconds: 20);
  OAuthPkcePair? _pending;
  DateTime? _deadline;
  int _revision = 0;
  InstagramAccountIssue? issue;

  static bool accepts(Uri uri) =>
      uri.hasAuthority &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      (uri.scheme == 'https' ||
          uri.scheme == 'http' &&
              const {'127.0.0.1', '::1'}.contains(uri.host));

  bool get configured => broker != null && accepts(broker!);

  InstagramAccount? get account {
    final raw = _vault.getSecret(_key);
    if (!configured || raw == null) return null;
    try {
      final data = jsonDecode(raw);
      if (data is Map<String, dynamic> && data['broker'] == broker.toString()) {
        return InstagramAccount.parse(data);
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  InstagramAuthorization get availability => !configured
      ? InstagramAuthorization.configurationRequired
      : account?.expired == false
      ? InstagramAuthorization.ready
      : InstagramAuthorization.authorizationRequired;

  Future<InstagramAuthorization> begin() async {
    if (!configured) return InstagramAuthorization.configurationRequired;
    final revision = ++_revision;
    _pending = null;
    issue = null;
    final pair = OAuthPkcePair.generate();
    try {
      final result = await _call('authorize', {
        'state': pair.state,
        'code_challenge': pair.codeChallenge,
        'code_challenge_method': 'S256',
      });
      if (revision != _revision) return InstagramAuthorization.denied;
      if (!result.ok) return _authorizationFailure(result);
      if (result.data['state'] != pair.state) {
        return InstagramAuthorization.stateMismatch;
      }
      final url = Uri.tryParse(
        result.data['authorization_url']?.toString() ?? '',
      );
      if (url == null ||
          !url.hasAuthority ||
          url.origin != broker!.origin ||
          url.userInfo.isNotEmpty ||
          url.hasFragment) {
        return InstagramAuthorization.denied;
      }
      _pending = pair;
      _deadline = DateTime.now().add(const Duration(minutes: 5));
      await _openBrowser(url);
      return InstagramAuthorization.pending;
    } on Exception {
      if (revision == _revision) _pending = null;
      return InstagramAuthorization.unavailable;
    }
  }

  Future<InstagramAuthorization> complete() async {
    if (!configured) return InstagramAuthorization.configurationRequired;
    final pair = _pending;
    if (pair == null || !DateTime.now().isBefore(_deadline!)) {
      _pending = null;
      return InstagramAuthorization.authorizationRequired;
    }
    _pending = null;
    final revision = _revision;
    try {
      final result = await _call('token', {
        'state': pair.state,
        'code_verifier': pair.codeVerifier,
      });
      if (revision != _revision) return InstagramAuthorization.denied;
      if (result.data['state'] != pair.state) {
        return InstagramAuthorization.stateMismatch;
      }
      if (result.status == 202) {
        _pending = pair;
        return InstagramAuthorization.pending;
      }
      return _save(result);
    } on Exception {
      if (revision == _revision) _pending = pair;
      return InstagramAuthorization.unavailable;
    }
  }

  Future<InstagramAuthorization> renew(String accountId) async {
    if (!configured) return InstagramAuthorization.configurationRequired;
    final previous = account;
    if (previous == null || previous.id != accountId) {
      return InstagramAuthorization.authorizationRequired;
    }
    final revision = _revision;
    try {
      final result = await _call('renew', {
        'account_id': accountId,
      }, authorization: 'Bearer ${previous.accessToken}');
      if (revision != _revision) return InstagramAuthorization.denied;
      if (result.needsAuthorization) _vault.deleteSecret(_key);
      return _save(result, expectedId: accountId);
    } on Exception {
      return InstagramAuthorization.unavailable;
    }
  }

  Future<bool> disconnect() async {
    ++_revision;
    _pending = null;
    final previous = account;
    _vault.deleteSecret(_key);
    if (previous == null) return true;
    try {
      final response = await _call('revoke', {
        'account_id': previous.id,
      }, authorization: 'Bearer ${previous.accessToken}');
      return response.ok;
    } on Exception {
      return false;
    }
  }

  void invalidate() => _vault.deleteSecret(_key);

  InstagramAuthorization _save(
    InstagramHttpResponse response, {
    String? expectedId,
  }) {
    if (!response.ok) return _authorizationFailure(response);
    final type = response.data['account_type'];
    final scopes = response.data['scopes'];
    issue = type is String && !const {'BUSINESS', 'CREATOR'}.contains(type)
        ? InstagramAccountIssue.unsupportedAccount
        : response.data['page_can_publish'] == false ||
              scopes is List && !instagramPublishScopes.every(scopes.contains)
        ? InstagramAccountIssue.insufficientPermissions
        : null;
    final validated = InstagramAccount.parse(response.data);
    if (validated == null ||
        validated.expired ||
        (expectedId != null && validated.id != expectedId)) {
      return InstagramAuthorization.authorizationRequired;
    }
    _vault.setSecret(
      _key,
      jsonEncode({
        'access_token': validated.accessToken,
        'account_id': validated.id,
        'account_type': response.data['account_type'],
        'page_id': response.data['page_id'],
        'page_can_publish': true,
        'username': validated.username,
        'expires_at': validated.expiresAt.toUtc().toIso8601String(),
        'scopes': validated.scopes,
        'broker': broker.toString(),
      }),
    );
    return InstagramAuthorization.ready;
  }

  InstagramAuthorization _authorizationFailure(InstagramHttpResponse result) =>
      result.transient
      ? InstagramAuthorization.unavailable
      : InstagramAuthorization.authorizationRequired;

  Future<InstagramHttpResponse> _call(
    String endpoint,
    Map<String, Object> body, {
    String? authorization,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      return await instagramRequest(
        client,
        'POST',
        broker!.replace(
          pathSegments: [
            ...broker!.pathSegments.where((part) => part.isNotEmpty),
            endpoint,
          ],
        ),
        _timeout,
        json: body,
        authorization: authorization,
      );
    } finally {
      client.close(force: true);
    }
  }
}
