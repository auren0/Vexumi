import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// RFC 7636 PKCE helper using `Random.secure()` and SHA-256 (`package:crypto`).
class OAuthPkcePair {
  const OAuthPkcePair({
    required this.codeVerifier,
    required this.codeChallenge,
    required this.state,
  });

  final String codeVerifier;
  final String codeChallenge;
  final String state;

  static const String _chars =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  static OAuthPkcePair generate() {
    final rng = math.Random.secure();
    final verifierBuf = StringBuffer();
    for (var i = 0; i < 64; i++) {
      verifierBuf.write(_chars[rng.nextInt(_chars.length)]);
    }
    final stateBuf = StringBuffer();
    for (var i = 0; i < 32; i++) {
      stateBuf.write(_chars[rng.nextInt(62)]);
    }
    final verifier = verifierBuf.toString();
    final challenge = challengeForVerifier(verifier);
    return OAuthPkcePair(
      codeVerifier: verifier,
      codeChallenge: challenge,
      state: stateBuf.toString(),
    );
  }

  static String challengeForVerifier(String codeVerifier) {
    final digest = sha256Bytes(Uint8List.fromList(ascii.encode(codeVerifier)));
    return base64UrlEncode(digest).replaceAll('=', '');
  }

  static Uint8List sha256Bytes(Uint8List input) {
    return Uint8List.fromList(crypto.sha256.convert(input).bytes);
  }
}
