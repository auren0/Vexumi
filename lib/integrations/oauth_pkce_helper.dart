import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:ffi/ffi.dart';

typedef _BCryptOpenAlgNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Pointer<ffi.Void>> phAlgorithm,
  ffi.Pointer<Utf16> pszAlgId,
  ffi.Pointer<Utf16> pszImplementation,
  ffi.Uint32 dwFlags,
);
typedef _BCryptOpenAlgDart = int Function(
  ffi.Pointer<ffi.Pointer<ffi.Void>> phAlgorithm,
  ffi.Pointer<Utf16> pszAlgId,
  ffi.Pointer<Utf16> pszImplementation,
  int dwFlags,
);

typedef _BCryptCloseAlgNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Void> hAlgorithm,
  ffi.Uint32 dwFlags,
);
typedef _BCryptCloseAlgDart = int Function(
  ffi.Pointer<ffi.Void> hAlgorithm,
  int dwFlags,
);

typedef _BCryptCreateHashNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Void> hAlgorithm,
  ffi.Pointer<ffi.Pointer<ffi.Void>> phHash,
  ffi.Pointer<ffi.Uint8> pbHashObject,
  ffi.Uint32 cbHashObject,
  ffi.Pointer<ffi.Uint8> pbSecret,
  ffi.Uint32 cbSecret,
  ffi.Uint32 dwFlags,
);
typedef _BCryptCreateHashDart = int Function(
  ffi.Pointer<ffi.Void> hAlgorithm,
  ffi.Pointer<ffi.Pointer<ffi.Void>> phHash,
  ffi.Pointer<ffi.Uint8> pbHashObject,
  int cbHashObject,
  ffi.Pointer<ffi.Uint8> pbSecret,
  int cbSecret,
  int dwFlags,
);

typedef _BCryptHashDataNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Void> hHash,
  ffi.Pointer<ffi.Uint8> pbInput,
  ffi.Uint32 cbInput,
  ffi.Uint32 dwFlags,
);
typedef _BCryptHashDataDart = int Function(
  ffi.Pointer<ffi.Void> hHash,
  ffi.Pointer<ffi.Uint8> pbInput,
  int cbInput,
  int dwFlags,
);

typedef _BCryptFinishHashNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Void> hHash,
  ffi.Pointer<ffi.Uint8> pbOutput,
  ffi.Uint32 cbOutput,
  ffi.Uint32 dwFlags,
);
typedef _BCryptFinishHashDart = int Function(
  ffi.Pointer<ffi.Void> hHash,
  ffi.Pointer<ffi.Uint8> pbOutput,
  int cbOutput,
  int dwFlags,
);

typedef _BCryptDestroyHashNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Void> hHash,
);
typedef _BCryptDestroyHashDart = int Function(
  ffi.Pointer<ffi.Void> hHash,
);

/// RFC 7636 PKCE helper using Windows CNG (`bcrypt.dll`) for SHA-256.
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
    final digest = sha256Bytes(Uint8List.fromList(ascii.encode(verifier)));
    final challenge = base64UrlEncode(digest).replaceAll('=', '');
    return OAuthPkcePair(
      codeVerifier: verifier,
      codeChallenge: challenge,
      state: stateBuf.toString(),
    );
  }

  static Uint8List sha256Bytes(Uint8List input) {
    if (!Platform.isWindows) {
      return input;
    }
    final lib = ffi.DynamicLibrary.open('bcrypt.dll');
    final openAlg =
        lib.lookupFunction<_BCryptOpenAlgNative, _BCryptOpenAlgDart>(
            'BCryptOpenAlgorithmProvider');
    final closeAlg =
        lib.lookupFunction<_BCryptCloseAlgNative, _BCryptCloseAlgDart>(
            'BCryptCloseAlgorithmProvider');
    final createHash =
        lib.lookupFunction<_BCryptCreateHashNative, _BCryptCreateHashDart>(
            'BCryptCreateHash');
    final hashData =
        lib.lookupFunction<_BCryptHashDataNative, _BCryptHashDataDart>(
            'BCryptHashData');
    final finishHash =
        lib.lookupFunction<_BCryptFinishHashNative, _BCryptFinishHashDart>(
            'BCryptFinishHash');
    final destroyHash =
        lib.lookupFunction<_BCryptDestroyHashNative, _BCryptDestroyHashDart>(
            'BCryptDestroyHash');

    return using((arena) {
      final phAlg = arena<ffi.Pointer<ffi.Void>>();
      final algName = 'SHA256'.toNativeUtf16(allocator: arena);
      if (openAlg(phAlg, algName, ffi.nullptr, 0) != 0) {
        throw const FileSystemException('BCryptOpenAlgorithmProvider failed');
      }
      try {
        final phHash = arena<ffi.Pointer<ffi.Void>>();
        if (createHash(phAlg.value, phHash, ffi.nullptr, 0, ffi.nullptr, 0, 0) !=
            0) {
          throw const FileSystemException('BCryptCreateHash failed');
        }
        try {
          final inPtr = arena<ffi.Uint8>(math.max(1, input.length));
          if (input.isNotEmpty) {
            inPtr.asTypedList(input.length).setAll(0, input);
          }
          if (hashData(phHash.value, inPtr, input.length, 0) != 0) {
            throw const FileSystemException('BCryptHashData failed');
          }
          final outPtr = arena<ffi.Uint8>(32);
          if (finishHash(phHash.value, outPtr, 32, 0) != 0) {
            throw const FileSystemException('BCryptFinishHash failed');
          }
          return Uint8List.fromList(outPtr.asTypedList(32));
        } finally {
          destroyHash(phHash.value);
        }
      } finally {
        closeAlg(phAlg.value, 0);
      }
    });
  }
}
