import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

const _message = 'Password reset successful. Log in using the new password.';

class _TestStorage extends TokenStorageService {
  bool failCleanup = false;
  bool failMarkerWrite = false;
  bool restorationSuppressed = false;

  int cleanupCalls = 0;

  String? accessToken = 'fixture-access';
  String? refreshToken = 'fixture-refresh';

  @override
  Future<String?> readAccessToken() async {
    return accessToken;
  }

  @override
  Future<String?> readRefreshToken() async {
    return refreshToken;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    return restorationSuppressed;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    if (failMarkerWrite) {
      throw StateError('Simulated marker-write failure.');
    }

    restorationSuppressed = suppressed;
  }

  @override
  Future<void> clearTokens() async {
    cleanupCalls++;

    if (failCleanup) {
      throw StateError('Simulated cleanup failure.');
    }

    accessToken = null;
    refreshToken = null;
  }
}

class _TestApiClient extends ApiClient {
  _TestApiClient(super.storage);

  int requests = 0;
  int status = 200;
  Object? responseBody = {'message': _message};
  ApiException? failure;
  String? lastPath;
  Object? lastData;

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    requests++;
    lastPath = path;
    lastData = data;

    final error = failure;

    if (error != null) {
      throw error;
    }

    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: status,
      data: responseBody,
    );
  }
}

Future<PasswordResetResult> _confirm(AuthService service) {
  return service.confirmPasswordReset(
    uid: ' fictional-uid ',
    token: ' fictional-token ',
    newPassword: ' fictional-passphrase ',
    newPasswordConfirm: ' fictional-passphrase ',
  );
}

void main() {
  test('confirmed reset returns success and clears local tokens', () async {
    final storage = _TestStorage();
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _confirm(service);

    expect(result.message, _message);
    expect(result.localTokensCleared, isTrue);
    expect(storage.cleanupCalls, 1);
    expect(api.requests, 1);
    expect(api.lastPath, ApiConfig.passwordResetConfirmEndpoint);

    expect(api.lastData, {
      'uid': 'fictional-uid',
      'token': 'fictional-token',
      'new_password': ' fictional-passphrase ',
      'new_password_confirm': ' fictional-passphrase ',
    });
  });

  test('cleanup failure preserves confirmed reset outcome', () async {
    final storage = _TestStorage()..failCleanup = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _confirm(service);

    expect(result.message, _message);
    expect(result.localTokensCleared, isFalse);
    expect(api.requests, 1);
  });

  test('cleanup retry does not repeat password-reset request', () async {
    final storage = _TestStorage()..failCleanup = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    await _confirm(service);

    storage.failCleanup = false;

    expect(await service.retryPasswordResetTokenCleanup(), isTrue);
    expect(storage.cleanupCalls, 2);
    expect(api.requests, 1);
  });

  test('HTTP 400 does not clear local tokens', () async {
    final storage = _TestStorage();
    final api = _TestApiClient(storage)
      ..failure = const ApiException(
        'Invalid or expired password-reset information.',
        statusCode: 400,
      );
    final service = AuthService(api, storage);

    await expectLater(
      _confirm(service),
      throwsA(
        isA<ApiException>().having(
          (error) => error.statusCode,
          'statusCode',
          400,
        ),
      ),
    );

    expect(storage.cleanupCalls, 0);
    expect(api.requests, 1);
  });

  test('uncertain network failure does not clear tokens or retry', () async {
    final storage = _TestStorage();
    final api = _TestApiClient(
      storage,
    )..failure = const ApiException('The request timed out. Please try again.');
    final service = AuthService(api, storage);

    await expectLater(_confirm(service), throwsA(isA<ApiException>()));

    expect(storage.cleanupCalls, 0);
    expect(api.requests, 1);
  });

  test('HTTP 200 with missing message remains confirmed success', () async {
    final storage = _TestStorage();
    final api = _TestApiClient(storage)..responseBody = null;
    final service = AuthService(api, storage);

    final result = await _confirm(service);

    expect(result.message, _message);
    expect(result.localTokensCleared, isTrue);
    expect(storage.cleanupCalls, 1);
  });

  test('marker failure prevents password-reset confirmation request', () async {
    final storage = _TestStorage()..failMarkerWrite = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    await expectLater(
      _confirm(service),
      throwsA(isA<SessionStorageException>()),
    );

    expect(api.requests, 0);
    expect(storage.cleanupCalls, 0);
    expect(storage.accessToken, 'fixture-access');
    expect(storage.refreshToken, 'fixture-refresh');
  });

  test('cleanup failure keeps restoration suppressed', () async {
    final storage = _TestStorage()..failCleanup = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _confirm(service);

    expect(result.localTokensCleared, isFalse);
    expect(storage.restorationSuppressed, isTrue);
    expect(storage.accessToken, 'fixture-access');
    expect(storage.refreshToken, 'fixture-refresh');
    expect(api.requests, 1);
  });
}
