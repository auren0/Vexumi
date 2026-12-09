import 'platform_upload_clients.dart';

abstract interface class TikTokOAuthBroker {
  Future<({OAuthTokenBundle? bundle, String? error})> exchange({
    required String clientKey,
    required String code,
    required String redirectUri,
    required String verifier,
    required bool isRu,
  });

  Future<({OAuthTokenBundle? bundle, String? error})> refresh({
    required String clientKey,
    required String refreshToken,
    required bool isRu,
  });

  Future<void> revoke({required String clientKey, required String accessToken});
}

class HttpTikTokOAuthBroker implements TikTokOAuthBroker {
  HttpTikTokOAuthBroker(this.base, this.api) {
    if (!accepts(base)) {
      throw ArgumentError('Invalid TikTok OAuth broker endpoint');
    }
  }

  static bool accepts(Uri base) =>
      base.hasAuthority &&
      base.userInfo.isEmpty &&
      !base.hasQuery &&
      !base.hasFragment &&
      (base.scheme == 'https' ||
          base.scheme == 'http' &&
              const {'localhost', '127.0.0.1', '::1'}.contains(base.host));

  final Uri base;
  final OfficialPlatformApiClients api;

  String _endpoint(String endpoint) => base
      .replace(
        pathSegments: [
          ...base.pathSegments.where((segment) => segment.isNotEmpty),
          endpoint,
        ],
      )
      .toString();

  @override
  Future<({OAuthTokenBundle? bundle, String? error})> exchange({
    required String clientKey,
    required String code,
    required String redirectUri,
    required String verifier,
    required bool isRu,
  }) => api.exchangeAuthorizationCode(
    tokenEndpointUrl: _endpoint('token'),
    formFields: {
      'grant_type': 'authorization_code',
      'client_key': clientKey,
      'code': code,
      'redirect_uri': redirectUri,
      'code_verifier': verifier,
    },
    platformLabel: 'TikTok OAuth broker',
    isRu: isRu,
  );

  @override
  Future<({OAuthTokenBundle? bundle, String? error})> refresh({
    required String clientKey,
    required String refreshToken,
    required bool isRu,
  }) => api.exchangeAuthorizationCode(
    tokenEndpointUrl: _endpoint('token'),
    formFields: {
      'grant_type': 'refresh_token',
      'client_key': clientKey,
      'refresh_token': refreshToken,
    },
    platformLabel: 'TikTok OAuth broker',
    isRu: isRu,
  );

  @override
  Future<void> revoke({
    required String clientKey,
    required String accessToken,
  }) => api.revokeToken(
    revokeUrl: _endpoint('revoke'),
    formFields: {'client_key': clientKey, 'token': accessToken},
  );
}
