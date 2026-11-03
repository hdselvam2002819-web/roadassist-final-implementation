import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;

  @override
  Future<String?> readAccessToken() async => access;

  @override
  Future<String?> readRefreshToken() async => refresh;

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

class _RecordingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);

    return ResponseBody.fromString(
      '{"ok":true}',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

String? _authorization(RequestOptions options) {
  for (final entry in options.headers.entries) {
    if (entry.key.toLowerCase() == 'authorization') {
      return entry.value?.toString();
    }
  }

  return null;
}

void main() {
  test('public and protected endpoints are classified correctly', () {
    const publicPaths = [
      ApiConfig.healthEndpoint,
      ApiConfig.registerEndpoint,
      ApiConfig.loginEndpoint,
      ApiConfig.tokenRefreshEndpoint,
      ApiConfig.verifyEmailEndpoint,
      ApiConfig.resendVerificationEndpoint,
      ApiConfig.passwordResetRequestEndpoint,
      ApiConfig.passwordResetConfirmEndpoint,
    ];

    for (final path in publicPaths) {
      expect(
        ApiConfig.isPublicEndpoint(path),
        isTrue,
        reason: '$path should be public.',
      );
    }

    const protectedPaths = [
      ApiConfig.meEndpoint,
      ApiConfig.logoutEndpoint,
      ApiConfig.profileImageEndpoint,
    ];

    for (final path in protectedPaths) {
      expect(
        ApiConfig.isPublicEndpoint(path),
        isFalse,
        reason: '$path should be protected.',
      );
    }
  });

  test('unvalidated stored tokens are not attached to requests', () async {
    final storage = _MemoryStorage()
      ..access = 'unvalidated-access'
      ..refresh = 'unvalidated-refresh';

    final adapter = _RecordingAdapter();

    final dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl))
      ..httpClientAdapter = adapter;

    final api = ApiClient(storage, dio: dio);

    await api.get(ApiConfig.meEndpoint);

    expect(adapter.requests.length, 1);
    expect(_authorization(adapter.requests.single), isNull);
    expect(api.sessionTokens.activeTokens, isNull);
  });

  test('staged validation token is used only for its request', () async {
    final storage = _MemoryStorage();
    final adapter = _RecordingAdapter();

    final dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl))
      ..httpClientAdapter = adapter;

    final api = ApiClient(storage, dio: dio);

    await api.getWithAccessToken(
      ApiConfig.meEndpoint,
      accessToken: 'staged-validation-access',
    );

    await api.get(ApiConfig.meEndpoint);

    await api.getWithAccessToken(
      ApiConfig.loginEndpoint,
      accessToken: 'must-not-be-sent',
    );

    expect(adapter.requests.length, 3);

    expect(
      _authorization(adapter.requests[0]),
      'Bearer staged-validation-access',
    );

    expect(_authorization(adapter.requests[1]), isNull);
    expect(_authorization(adapter.requests[2]), isNull);

    expect(
      adapter.requests[0].extra.containsKey('roadassist_staged_access_token'),
      isFalse,
    );

    expect(api.sessionTokens.activeTokens, isNull);
  });

  test('accepted token reaches protected but not public endpoints', () async {
    final storage = _MemoryStorage();
    final adapter = _RecordingAdapter();

    final dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl))
      ..httpClientAdapter = adapter;

    final api = ApiClient(storage, dio: dio);
    final version = api.sessionTokens.beginLifecycle();

    await api.sessionTokens.commitValidatedSession(
      version,
      const SessionTokenPair(
        accessToken: 'accepted-access',
        refreshToken: 'accepted-refresh',
      ),
    );

    await api.get(ApiConfig.meEndpoint);
    await api.get(ApiConfig.profileImageEndpoint);

    const publicPaths = [
      ApiConfig.healthEndpoint,
      ApiConfig.registerEndpoint,
      ApiConfig.loginEndpoint,
      ApiConfig.tokenRefreshEndpoint,
      ApiConfig.verifyEmailEndpoint,
      ApiConfig.resendVerificationEndpoint,
      ApiConfig.passwordResetRequestEndpoint,
      ApiConfig.passwordResetConfirmEndpoint,
    ];

    for (final path in publicPaths) {
      await api.get(path);
    }

    expect(_authorization(adapter.requests[0]), 'Bearer accepted-access');

    expect(_authorization(adapter.requests[1]), 'Bearer accepted-access');

    for (final request in adapter.requests.skip(2)) {
      expect(
        _authorization(request),
        isNull,
        reason: '${request.path} must not receive a saved JWT.',
      );
    }

    expect(storage.access, 'accepted-access');
    expect(storage.refresh, 'accepted-refresh');
    expect(storage.marker, isFalse);
  });

  test('outdated headers are replaced and cleanup removes access', () async {
    final storage = _MemoryStorage();
    final adapter = _RecordingAdapter();

    final dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl))
      ..httpClientAdapter = adapter;

    final api = ApiClient(storage, dio: dio);
    final version = api.sessionTokens.beginLifecycle();

    await api.sessionTokens.commitValidatedSession(
      version,
      const SessionTokenPair(
        accessToken: 'accepted-access',
        refreshToken: 'accepted-refresh',
      ),
    );

    await dio.get<dynamic>(
      ApiConfig.meEndpoint,
      options: Options(headers: {'authorization': 'Bearer outdated-access'}),
    );

    expect(_authorization(adapter.requests.last), 'Bearer accepted-access');

    expect(await api.sessionTokens.clearCredentials(version), isTrue);

    await api.get(ApiConfig.meEndpoint);

    expect(_authorization(adapter.requests.last), isNull);
    expect(api.sessionTokens.activeTokens, isNull);
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(storage.marker, isTrue);
  });
}
