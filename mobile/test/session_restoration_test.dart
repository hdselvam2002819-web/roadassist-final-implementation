import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

final Map<String, dynamic> _testUser = {
  'id': 1,
  'username': 'fictional_driver',
  'email': 'driver@example.test',
  'role': 'driver',
  'phone_number': '0000000000',
  'is_email_verified': true,
  'profile_image': null,
};

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;
  bool failReads = false;

  @override
  Future<String?> readAccessToken() async {
    if (failReads) {
      throw StateError('Simulated storage read failure.');
    }
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    if (failReads) {
      throw StateError('Simulated storage read failure.');
    }
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async => marker;

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    access = null;
    refresh = null;
  }
}

class _TestApiClient extends ApiClient {
  _TestApiClient(super.storage);

  int meCalls = 0;
  int refreshCalls = 0;
  int loginCalls = 0;

  ApiException? meError;
  ApiException? refreshError;

  Object? refreshBody = {'access': 'renewed-access'};

  Completer<void>? refreshPause;

  final validatedTokens = <String>[];

  Response<dynamic> _response(String path, Object? data) {
    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: data,
    );
  }

  @override
  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) async {
    if (path != ApiConfig.meEndpoint) {
      throw StateError('Unexpected test endpoint.');
    }

    meCalls++;
    validatedTokens.add(accessToken);

    final error = meError;
    if (error != null) {
      throw error;
    }

    if (accessToken == 'expired-access') {
      throw const ApiException('Access token expired.', statusCode: 401);
    }

    return _response(path, _testUser);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    if (path == ApiConfig.tokenRefreshEndpoint) {
      refreshCalls++;

      final pause = refreshPause;
      if (pause != null) {
        await pause.future;
      }

      final error = refreshError;
      if (error != null) {
        throw error;
      }

      return _response(path, refreshBody);
    }

    if (path == ApiConfig.loginEndpoint) {
      loginCalls++;

      return _response(path, {
        'access': 'login-access',
        'refresh': 'login-refresh',
        'user': _testUser,
      });
    }

    throw StateError('Unexpected test endpoint.');
  }
}

Future<SessionRestorationResult> _restore(AuthService service) {
  final version = service.sessionTokens.beginLifecycle();
  return service.restoreSession(version: version);
}

void main() {
  test('no stored credentials opens normal Login', () async {
    final storage = _MemoryStorage();
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.signedOut);
    expect(result.user, isNull);
    expect(api.meCalls, 0);
    expect(api.refreshCalls, 0);
  });

  test('empty credentials with marker still open Login', () async {
    final storage = _MemoryStorage()..marker = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.signedOut);
    expect(api.meCalls, 0);
    expect(api.refreshCalls, 0);
  });

  test('suppression blocks old stored credentials', () async {
    final storage = _MemoryStorage()
      ..marker = true
      ..access = 'old-access'
      ..refresh = 'old-refresh';

    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.suppressed);
    expect(result.user, isNull);
    expect(api.meCalls, 0);
    expect(api.refreshCalls, 0);
  });

  test('valid access token restores validated identity', () async {
    final storage = _MemoryStorage()
      ..access = 'valid-access'
      ..refresh = 'valid-refresh';

    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.authenticated);
    expect(result.user?.username, 'fictional_driver');
    expect(result.user?.role, 'driver');
    expect(api.meCalls, 1);
    expect(api.refreshCalls, 0);
    expect(api.validatedTokens, ['valid-access']);
    expect(service.sessionTokens.activeTokens?.accessToken, 'valid-access');
  });

  test('expired access refreshes and restores identity', () async {
    final storage = _MemoryStorage()
      ..access = 'expired-access'
      ..refresh = 'valid-refresh';

    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.authenticated);
    expect(result.user?.id, 1);
    expect(api.meCalls, 2);
    expect(api.refreshCalls, 1);
    expect(api.validatedTokens, ['expired-access', 'renewed-access']);
    expect(storage.access, 'renewed-access');
    expect(storage.refresh, 'valid-refresh');
    expect(storage.marker, isFalse);
  });

  test('refresh-only session can be restored', () async {
    final storage = _MemoryStorage()..refresh = 'valid-refresh';

    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.authenticated);
    expect(api.refreshCalls, 1);
    expect(api.meCalls, 1);
    expect(storage.access, 'renewed-access');
  });

  test('replacement refresh token is saved when provided', () async {
    final storage = _MemoryStorage()..refresh = 'valid-refresh';

    final api = _TestApiClient(
      storage,
    )..refreshBody = {'access': 'renewed-access', 'refresh': 'rotated-refresh'};

    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.authenticated);
    expect(storage.refresh, 'rotated-refresh');
    expect(service.sessionTokens.activeTokens?.refreshToken, 'rotated-refresh');
  });

  test('rejected refresh token clears the saved session', () async {
    final storage = _MemoryStorage()
      ..access = 'expired-access'
      ..refresh = 'invalid-refresh';

    final api = _TestApiClient(storage)
      ..refreshError = const ApiException(
        'Refresh token rejected.',
        statusCode: 401,
      );

    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.signedOut);
    expect(result.user, isNull);
    expect(api.refreshCalls, 1);
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(storage.marker, isTrue);
  });

  test('temporary me failure retains stored credentials', () async {
    final storage = _MemoryStorage()
      ..access = 'valid-access'
      ..refresh = 'valid-refresh';

    final api = _TestApiClient(storage)
      ..meError = const ApiException('Unable to connect. Please try again.');

    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.temporaryFailure);
    expect(result.user, isNull);
    expect(api.refreshCalls, 0);
    expect(storage.access, 'valid-access');
    expect(storage.refresh, 'valid-refresh');
  });

  test('temporary refresh failure retains stored credentials', () async {
    final storage = _MemoryStorage()
      ..access = 'expired-access'
      ..refresh = 'valid-refresh';

    final api = _TestApiClient(storage)
      ..refreshError = const ApiException(
        'The request timed out. Please try again.',
      );

    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.temporaryFailure);
    expect(storage.access, 'expired-access');
    expect(storage.refresh, 'valid-refresh');
    expect(storage.marker, isFalse);
  });

  test('malformed refresh response does not authenticate', () async {
    final storage = _MemoryStorage()
      ..access = 'expired-access'
      ..refresh = 'valid-refresh';

    final api = _TestApiClient(storage)
      ..refreshBody = {'unexpected': 'response'};

    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.temporaryFailure);
    expect(result.user, isNull);
    expect(storage.refresh, 'valid-refresh');
    expect(service.sessionTokens.activeTokens, isNull);
  });

  test('missing refresh token produces safe recovery state', () async {
    final storage = _MemoryStorage()..access = 'valid-access';
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.storageFailure);
    expect(result.user, isNull);
    expect(storage.access, 'valid-access');
    expect(api.meCalls, 0);
  });

  test('secure storage read failure does not authenticate', () async {
    final storage = _MemoryStorage()..failReads = true;
    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final result = await _restore(service);

    expect(result.status, SessionStatus.storageFailure);
    expect(result.user, isNull);
    expect(api.meCalls, 0);
    expect(api.refreshCalls, 0);
  });

  test('concurrent renewal calls share one refresh request', () async {
    final storage = _MemoryStorage();
    final pause = Completer<void>();

    final api = _TestApiClient(storage)..refreshPause = pause;
    final service = AuthService(api, storage);
    final version = service.sessionTokens.beginLifecycle();

    final first = service.refreshAndValidateSession(
      version: version,
      refreshToken: 'valid-refresh',
    );

    final second = service.refreshAndValidateSession(
      version: version,
      refreshToken: 'valid-refresh',
    );

    expect(identical(first, second), isTrue);

    pause.complete();

    final users = await Future.wait([first, second]);

    expect(api.refreshCalls, 1);
    expect(api.meCalls, 1);
    expect(users.first.id, 1);
    expect(users.last.id, 1);
  });

  test('old refresh cannot save tokens after a new lifecycle', () async {
    final storage = _MemoryStorage();
    final pause = Completer<void>();

    final api = _TestApiClient(storage)..refreshPause = pause;
    final service = AuthService(api, storage);

    final oldVersion = service.sessionTokens.beginLifecycle();

    final oldResult = service.refreshAndValidateSession(
      version: oldVersion,
      refreshToken: 'old-refresh',
    );

    // The old network request is still pending.
    service.sessionTokens.beginLifecycle();

    pause.complete();

    await expectLater(oldResult, throwsA(isA<ObsoleteSessionOperation>()));

    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(service.sessionTokens.activeTokens, isNull);
  });

  test('fresh Login validates identity before saving tokens', () async {
    final storage = _MemoryStorage()
      ..access = 'old-access'
      ..refresh = 'old-refresh';

    final api = _TestApiClient(storage);
    final service = AuthService(api, storage);

    final user = await service.login(
      email: 'driver@example.test',
      password: 'fictional-password',
    );

    expect(user.id, 1);
    expect(user.role, 'driver');

    expect(api.loginCalls, 1);
    expect(api.meCalls, 1);
    expect(api.validatedTokens, ['login-access']);

    expect(storage.access, 'login-access');
    expect(storage.refresh, 'login-refresh');
    expect(storage.marker, isFalse);
  });
}
