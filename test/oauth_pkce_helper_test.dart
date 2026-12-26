import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/integrations/oauth_pkce_helper.dart';

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('OAuthPkcePair', () {
    test('sha256Bytes matches standard FIPS 180-4 vectors', () {
      expect(
        _hex(OAuthPkcePair.sha256Bytes(Uint8List(0))),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        _hex(OAuthPkcePair.sha256Bytes(Uint8List.fromList(utf8.encode('abc')))),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('challengeForVerifier matches RFC 7636 Appendix B test vector', () {
      const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
      const expectedChallenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';
      expect(OAuthPkcePair.challengeForVerifier(verifier), expectedChallenge);
    });

    test('generate produces RFC 7636 compliant, unique S256 pairs', () {
      final unreserved = RegExp(r'^[A-Za-z0-9\-._~]+$');
      final alphaNum = RegExp(r'^[A-Za-z0-9]+$');
      final verifiers = <String>{};
      final challenges = <String>{};
      final states = <String>{};

      for (var i = 0; i < 64; i++) {
        final pair = OAuthPkcePair.generate();
        expect(pair.codeVerifier.length, inInclusiveRange(43, 128));
        expect(pair.codeVerifier.length, 64);
        expect(unreserved.hasMatch(pair.codeVerifier), isTrue);

        expect(pair.state.length, 32);
        expect(alphaNum.hasMatch(pair.state), isTrue);

        expect(pair.codeChallenge.length, 43);
        expect(pair.codeChallenge.contains('='), isFalse);
        expect(pair.codeChallenge, isNot(equals(pair.codeVerifier)));
        expect(
          pair.codeChallenge,
          OAuthPkcePair.challengeForVerifier(pair.codeVerifier),
        );

        verifiers.add(pair.codeVerifier);
        challenges.add(pair.codeChallenge);
        states.add(pair.state);
      }

      expect(verifiers.length, 64);
      expect(challenges.length, 64);
      expect(states.length, 64);
    });
  });
}
