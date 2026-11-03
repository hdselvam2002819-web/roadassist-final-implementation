import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class TokenStorageService {
  const TokenStorageService();

  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  static const String _accessTokenKey = 'roadassist_access_token';
  static const String _refreshTokenKey = 'roadassist_refresh_token';
  static const String _restorationSuppressedKey =
      'roadassist_restore_suppressed';

  Future<String?> readAccessToken() {
    return _storage.read(key: _accessTokenKey);
  }

  Future<String?> readRefreshToken() {
    return _storage.read(key: _refreshTokenKey);
  }

  Future<bool> readRestorationSuppressed() async {
    final value = await _storage.read(key: _restorationSuppressedKey);

    if (value == null || value == '0') {
      return false;
    }

    if (value == '1') {
      return true;
    }

    throw StateError('Unrecognized session safety state.');
  }

  Future<void> writeRestorationSuppressed(bool suppressed) {
    return _storage.write(
      key: _restorationSuppressedKey,
      value: suppressed ? '1' : '0',
    );
  }

  Future<void> saveTokens({
    required String accessToken,
    required String refreshToken,
  }) async {
    await saveAccessToken(accessToken);
    await saveRefreshToken(refreshToken);
  }

  Future<void> saveAccessToken(String accessToken) {
    return _storage.write(key: _accessTokenKey, value: accessToken);
  }

  Future<void> saveRefreshToken(String refreshToken) {
    return _storage.write(key: _refreshTokenKey, value: refreshToken);
  }

  Future<void> clearTokens() async {
    Object? firstError;
    StackTrace? firstStackTrace;

    try {
      await _storage.delete(key: _accessTokenKey);
    } catch (error, stackTrace) {
      firstError = error;
      firstStackTrace = stackTrace;
    }

    try {
      await _storage.delete(key: _refreshTokenKey);
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }
}
