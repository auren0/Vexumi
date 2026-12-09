# vexumi

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## Desktop publishing configuration

YouTube requires an enabled YouTube Data API project and a Google OAuth **Desktop app** client ID. The browser flow uses loopback and PKCE. Authorize upload and read scopes so processing can be confirmed. The Google project controls quotas. Channel features control custom thumbnails and the available upload features.

TikTok requires a registered Desktop Login Kit app and a separate OAuth broker. Configure its base URL with `--dart-define=VEXUMI_TIKTOK_OAUTH_BROKER=https://broker.example/tiktok`. HTTP is supported only for loopback testing. Register `http://127.0.0.1:*/callback` in the Login Kit configuration.

- `POST /tiktok/token` accepts URL-encoded `grant_type=authorization_code`, `client_key`, `code`, `redirect_uri` and `code_verifier`, or `grant_type=refresh_token`, `client_key` and `refresh_token`. Return TikTok's `access_token`, `expires_in` and granted `scope`, with the refresh token used for subsequent broker calls. The broker can issue an opaque refresh handle and retain the TikTok refresh token server-side.
- `POST /tiktok/revoke` accepts `client_key` and `token` and performs provider revocation. The broker must allowlist its registered client and callback, enforce short-lived authorization and refresh exchanges, apply rate limits, protect its client secret, and keep tokens, authorization codes and session URLs out of logs.
- TikTok Direct Post requires `video.publish`, current creator permissions and any necessary audit. Inbox delivery requires `video.upload` and completion in TikTok. Provider age, account and visibility policies apply. TikTok's cancellation endpoint is documented for pull-from-URL. For local FILE_UPLOAD, stopping a transfer leaves remote outcome verification available.

The app stores resumable session URLs in the Windows DPAPI vault. SQLite records metadata snapshots, acknowledged byte counts, safe remote identifiers and state transitions. When the platform cannot establish the outcome of an old operation, Publish Studio keeps it pending reconciliation. A transfer holds a temporary verified copy of the MP4 during the operation, so the local drive needs enough space for that copy.

- [Google Desktop OAuth](https://developers.google.com/identity/protocols/oauth2/native-app)
- [YouTube Resumable Upload](https://developers.google.com/youtube/data/guides/using_resumable_upload_protocol)
- [TikTok Desktop Login Kit](https://developers.tiktok.com/docs/en/login-kit-desktop)
- [TikTok Content Sharing Guidelines](https://developers.tiktok.com/docs/en/content-sharing-guidelines)
- [TikTok Media Transfer Guide](https://developers.tiktok.com/docs/en/content-posting-api-media-transfer-guide)

