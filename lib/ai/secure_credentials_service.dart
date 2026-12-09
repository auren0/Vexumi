import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final class _DataBlob extends ffi.Struct {
  @ffi.Uint32()
  external int cbData;

  external ffi.Pointer<ffi.Uint8> pbData;
}

typedef _CryptProtectDataNative = ffi.Int32 Function(
  ffi.Pointer<_DataBlob> pDataIn,
  ffi.Pointer<Utf16> szDataDescr,
  ffi.Pointer<_DataBlob> pOptionalEntropy,
  ffi.Pointer<ffi.Void> pvReserved,
  ffi.Pointer<ffi.Void> pPromptStruct,
  ffi.Uint32 dwFlags,
  ffi.Pointer<_DataBlob> pDataOut,
);

typedef _CryptProtectDataDart = int Function(
  ffi.Pointer<_DataBlob> pDataIn,
  ffi.Pointer<Utf16> szDataDescr,
  ffi.Pointer<_DataBlob> pOptionalEntropy,
  ffi.Pointer<ffi.Void> pvReserved,
  ffi.Pointer<ffi.Void> pPromptStruct,
  int dwFlags,
  ffi.Pointer<_DataBlob> pDataOut,
);

typedef _CryptUnprotectDataNative = ffi.Int32 Function(
  ffi.Pointer<_DataBlob> pDataIn,
  ffi.Pointer<ffi.Pointer<Utf16>> ppszDataDescr,
  ffi.Pointer<_DataBlob> pOptionalEntropy,
  ffi.Pointer<ffi.Void> pvReserved,
  ffi.Pointer<ffi.Void> pPromptStruct,
  ffi.Uint32 dwFlags,
  ffi.Pointer<_DataBlob> pDataOut,
);

typedef _CryptUnprotectDataDart = int Function(
  ffi.Pointer<_DataBlob> pDataIn,
  ffi.Pointer<ffi.Pointer<Utf16>> ppszDataDescr,
  ffi.Pointer<_DataBlob> pOptionalEntropy,
  ffi.Pointer<ffi.Void> pvReserved,
  ffi.Pointer<ffi.Void> pPromptStruct,
  int dwFlags,
  ffi.Pointer<_DataBlob> pDataOut,
);

typedef _LocalFreeNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> hMem,
);
typedef _LocalFreeDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> hMem,
);

/// Windows Data Protection API (DPAPI) wrapper via `crypt32.dll`.
class WindowsDpapi {
  static const int _cryptProtectUiForbidden = 0x1;
  static final Uint8List _entropyBytes =
      Uint8List.fromList(utf8.encode('VexumiStudio::WindowsDPAPI::VaultV2'));

  static ffi.DynamicLibrary? _crypt32;
  static ffi.DynamicLibrary? _kernel32;
  static _CryptProtectDataDart? _protect;
  static _CryptUnprotectDataDart? _unprotect;
  static _LocalFreeDart? _localFree;

  static bool get isSupported => Platform.isWindows;

  static void _ensureLoaded() {
    if (_protect != null && _unprotect != null && _localFree != null) return;
    _crypt32 = ffi.DynamicLibrary.open('crypt32.dll');
    _kernel32 = ffi.DynamicLibrary.open('kernel32.dll');
    _protect = _crypt32!
        .lookupFunction<_CryptProtectDataNative, _CryptProtectDataDart>(
            'CryptProtectData');
    _unprotect = _crypt32!
        .lookupFunction<_CryptUnprotectDataNative, _CryptUnprotectDataDart>(
            'CryptUnprotectData');
    _localFree = _kernel32!
        .lookupFunction<_LocalFreeNative, _LocalFreeDart>('LocalFree');
  }

  static Uint8List protect(Uint8List plainBytes) {
    _ensureLoaded();
    return using((arena) {
      final inPtr = arena<ffi.Uint8>(plainBytes.length);
      inPtr.asTypedList(plainBytes.length).setAll(0, plainBytes);

      final entropyPtr = arena<ffi.Uint8>(_entropyBytes.length);
      entropyPtr.asTypedList(_entropyBytes.length).setAll(0, _entropyBytes);

      final inBlob = arena<_DataBlob>();
      inBlob.ref.cbData = plainBytes.length;
      inBlob.ref.pbData = inPtr;

      final entropyBlob = arena<_DataBlob>();
      entropyBlob.ref.cbData = _entropyBytes.length;
      entropyBlob.ref.pbData = entropyPtr;

      final outBlob = arena<_DataBlob>();
      final descr = 'VexumiStudioCredentials'.toNativeUtf16(allocator: arena);

      final ok = _protect!(
        inBlob,
        descr,
        entropyBlob,
        ffi.nullptr,
        ffi.nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      // Zero out plaintext buffer in native memory immediately.
      inPtr.asTypedList(plainBytes.length).fillRange(0, plainBytes.length, 0);

      if (ok == 0 || outBlob.ref.pbData == ffi.nullptr) {
        throw const FileSystemException(
            'Windows DPAPI CryptProtectData failed');
      }
      try {
        final len = outBlob.ref.cbData;
        return Uint8List.fromList(outBlob.ref.pbData.asTypedList(len));
      } finally {
        _localFree!(outBlob.ref.pbData.cast());
      }
    });
  }

  static Uint8List unprotect(Uint8List cipherBytes) {
    _ensureLoaded();
    return using((arena) {
      final inPtr = arena<ffi.Uint8>(cipherBytes.length);
      inPtr.asTypedList(cipherBytes.length).setAll(0, cipherBytes);

      final entropyPtr = arena<ffi.Uint8>(_entropyBytes.length);
      entropyPtr.asTypedList(_entropyBytes.length).setAll(0, _entropyBytes);

      final inBlob = arena<_DataBlob>();
      inBlob.ref.cbData = cipherBytes.length;
      inBlob.ref.pbData = inPtr;

      final entropyBlob = arena<_DataBlob>();
      entropyBlob.ref.cbData = _entropyBytes.length;
      entropyBlob.ref.pbData = entropyPtr;

      final outBlob = arena<_DataBlob>();

      final ok = _unprotect!(
        inBlob,
        ffi.nullptr,
        entropyBlob,
        ffi.nullptr,
        ffi.nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0 || outBlob.ref.pbData == ffi.nullptr) {
        throw const FileSystemException(
            'Windows DPAPI CryptUnprotectData failed');
      }
      try {
        final len = outBlob.ref.cbData;
        final result = Uint8List.fromList(outBlob.ref.pbData.asTypedList(len));
        outBlob.ref.pbData.asTypedList(len).fillRange(0, len, 0);
        return result;
      } finally {
        _localFree!(outBlob.ref.pbData.cast());
      }
    });
  }
}

/// Securely stores API keys and OAuth tokens outside project files and source
/// code, encrypted via Windows Protected Storage (DPAPI `CryptProtectData` /
/// `CryptUnprotectData`) in the user's application support directory.
class SecureCredentialsService {
  static const String _dpapiHeader = 'DPAPIv1:';

  Map<String, String> _memoryStore = {};
  String? _vaultFilePath;
  bool _loaded = false;

  bool get isUsingWindowsDpapi => WindowsDpapi.isSupported;

  String? get vaultFilePath => _vaultFilePath;

  Future<void> init({String? overrideDirectory}) async {
    if (_loaded &&
        (overrideDirectory == null ||
            (_vaultFilePath != null &&
                _vaultFilePath!.startsWith(overrideDirectory)))) {
      return;
    }
    final baseDir =
        overrideDirectory ?? (await getApplicationSupportDirectory()).path;
    final dir = Directory(p.join(baseDir, 'vexumi_data', 'secure'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    _vaultFilePath = p.join(dir.path, 'credentials.vault');
    _loadFromDisk();
    _loaded = true;
  }

  void _loadFromDisk() {
    final path = _vaultFilePath;
    if (path == null) return;
    final file = File(path);
    if (!file.existsSync()) return;
    try {
      final raw = file.readAsStringSync().trim();
      if (raw.isEmpty) return;
      if (raw.startsWith(_dpapiHeader) && WindowsDpapi.isSupported) {
        final cipher = base64Decode(raw.substring(_dpapiHeader.length));
        final plain = WindowsDpapi.unprotect(cipher);
        final decoded = jsonDecode(utf8.decode(plain));
        if (decoded is Map<String, dynamic>) {
          _memoryStore =
              decoded.map((k, v) => MapEntry(k, v?.toString() ?? ''));
        }
      } else {
        _memoryStore = {};
      }
    } catch (_) {
      _memoryStore = {};
    }
  }

  void _persistToDisk() {
    final path = _vaultFilePath;
    if (path == null) return;
    try {
      final plain = Uint8List.fromList(utf8.encode(jsonEncode(_memoryStore)));
      if (WindowsDpapi.isSupported) {
        final cipher = WindowsDpapi.protect(plain);
        File(path).writeAsStringSync(
          '$_dpapiHeader${base64Encode(cipher)}',
          flush: true,
        );
      }
    } catch (_) {}
  }

  void setSecret(String key, String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      _memoryStore.remove(key);
    } else {
      _memoryStore[key] = trimmed;
    }
    _persistToDisk();
  }

  String? getSecret(String key) {
    final val = _memoryStore[key];
    return (val == null || val.isEmpty) ? null : val;
  }

  void deleteSecret(String key) {
    _memoryStore.remove(key);
    _persistToDisk();
  }

  bool hasSecret(String key) {
    final val = _memoryStore[key];
    return val != null && val.isNotEmpty;
  }

  /// Redacts any stored secrets and common API key patterns from [message]
  /// so keys never leak into logs, UI notices, or benchmark reports.
  String redactSecrets(String message) {
    var safe = message;
    for (final secret in _memoryStore.values) {
      if (secret.length >= 6 && safe.contains(secret)) {
        safe = safe.replaceAll(secret, '[REDACTED_KEY]');
      }
    }
    safe = safe.replaceAllMapped(
      RegExp(r'(Bearer\s+)[A-Za-z0-9._\-]{8,}', caseSensitive: false),
      (m) => '${m.group(1)}[REDACTED_TOKEN]',
    );
    safe = safe.replaceAll(
      RegExp(r'\bsk-[A-Za-z0-9_\-]{12,}\b'),
      '[REDACTED_API_KEY]',
    );
    safe = safe.replaceAll(
      RegExp(r'\bAIza[0-9A-Za-z_\-]{16,}\b'),
      '[REDACTED_GEMINI_KEY]',
    );
    return safe;
  }
}
