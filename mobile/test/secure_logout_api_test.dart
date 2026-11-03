import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

// Fictional labels only. None of these values is a real JWT.
const _accessA = 'fixture-account-a-access';
const _refreshA = 'fixture-account-a-refresh';
const _renewedAccessA = 'fixture-account-a-renewed-access';
const _renewedRefreshA = 'fixture-account-a-renewed-refresh';
const _accessB = 'fixture-account-b-access';
const _refreshB = 'fixture-account-b-refresh';
const _staleAccess = 'fixture-stale-default-access';

const _pairA = SessionTokenPair(
  accessToken: _accessA,
  refreshToken: _refreshA,
  validatedUserId: 1,
);

const _renewedPairA = SessionTokenPair(
  accessToken: _renewedAccessA,
  refreshToken: _renewedRefreshA,
  validatedUserId: 1,
);

const _pairB = SessionTokenPair(
  accessToken: _accessB,
  refreshToken: _refreshB,
  validatedUserId: 2,
);

const _secrets = [
  _accessA,
  _refreshA,
  _renewedAccessA,
  _renewedRefreshA,
  _accessB,
  _refreshB,
  _staleAccess,
];

// Failure watchdog only, not a synchronization delay or a measurement
// of the production client's network timeouts.
const _watchdog = Duration(seconds: 5);

Uri get _logoutUri =>
    Uri.parse(ApiConfig.baseUrl).resolve(ApiConfig.logoutEndpoint);

ResponseBody _json(
  int status,
  Object? body, {
  Map<String, List<String>> headers = const {},
}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      ...headers,
    },
  );
}

Matcher _apiError(int? status, {String? message}) {
  final matcher = isA<ApiException>().having(
    (error) => error.statusCode,
    'statusCode',
    status,
  );

  if (message == null) {
    return matcher;
  }

  return matcher.having((error) => error.userMessage, 'userMessage', message);
}

Future<ApiException> _captureApiError(Future<dynamic> Function() action) async {
  try {
    await action().timeout(_watchdog);
  } on ApiException catch (error) {
    return error;
  }

  throw StateError('Expected an ApiException.');
}

void _expectNoSecrets(String text) {
  for (final secret in _secrets) {
    expect(text, isNot(contains(secret)));
  }
}

class _Barrier {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future;

  bool get isReleased => _released.isCompleted;

  Future<void> pause() {
    if (!_entered.isCompleted) {
      _entered.complete();
    }

    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) {
      _released.complete();
    }
  }
}

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;

  bool denyOperations = false;
  final operations = <String>[];

  void _record(String operation) {
    operations.add(operation);

    if (denyOperations) {
      throw StateError(
        'Secure storage must not be accessed by logout transport.',
      );
    }
  }

  @override
  Future<String?> readAccessToken() async {
    _record('read:access');
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    _record('read:refresh');
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    _record('read:marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    _record('write:marker');
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    _record('write:access');
    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    _record('write:refresh');
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    _record('clear');
    access = null;
    refresh = null;
  }
}

class _Call {
  _Call(RequestOptions options, this.bodyText)
    : uri = options.uri,
      method = options.method.toUpperCase(),
      headers = Map<String, dynamic>.from(options.headers),
      connectTimeout = options.connectTimeout,
      sendTimeout = options.sendTimeout,
      receiveTimeout = options.receiveTimeout,
      followRedirects = options.followRedirects,
      maxRedirects = options.maxRedirects,
      contentType = options.contentType,
      responseType = options.responseType,
      accepts200 = options.validateStatus(200),
      accepts400 = options.validateStatus(400),
      accepts401 = options.validateStatus(401),
      accepts204 = options.validateStatus(204),
      extraDescriptions = options.extra.values
          .map((value) => value.toString())
          .toList(growable: false);

  final Uri uri;
  final String method;
  final Map<String, dynamic> headers;
  final String bodyText;

  final Duration? connectTimeout;
  final Duration? sendTimeout;
  final Duration? receiveTimeout;

  final bool followRedirects;
  final int maxRedirects;
  final String? contentType;
  final ResponseType responseType;

  final bool accepts200;
  final bool accepts400;
  final bool accepts401;
  final bool accepts204;

  final List<String> extraDescriptions;

  Object? get jsonBody => bodyText.isEmpty ? null : jsonDecode(bodyText);

  List<String> get authorizationValues {
    return headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();
  }
}

typedef _Responder = FutureOr<ResponseBody> Function(
  RequestOptions options,
  _Call call,
);

class _RecordingAdapter implements HttpClientAdapter {
  final calls = <_Call>[];

  // Intentionally retained only to test redispatch of consumed options.
  // Normal assertions use immutable _Call snapshots instead.
  final rawRequests = <RequestOptions>[];

  late _Responder respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = requestStream == null
        ? <int>[]
        : await requestStream.expand<int>((chunk) => chunk).toList();

    final call = _Call(options, utf8.decode(bytes));

    calls.add(call);
    rawRequests.add(options);

    return await respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({
    String? injectedBaseUrl,
    Map<String, dynamic> defaultHeaders = const {},
    bool acceptAllStatuses = false,
    void Function(RequestOptions)? beforeClient,
  }) {
    dio = Dio(
      BaseOptions(
        baseUrl: injectedBaseUrl ?? ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        validateStatus: acceptAllStatuses ? (_) => true : null,
        headers: {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
          ...defaultHeaders,
        },
      ),
    );

    adapter.respond = (_, _) => _json(200, {'message': 'Logout successful.'});

    dio.httpClientAdapter = adapter;

    if (beforeClient != null) {
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            beforeClient(options);
            handler.next(options);
          },
        ),
      );
    }

    api = ApiClient(storage, dio: dio);

    api.setRuntimeRenewalCallback(({required int version}) async {
      renewalCalls++;

      final step = renewalStep;
      if (step == null) {
        throw StateError('Unexpected runtime renewal.');
      }

      await step(version);
    });

    addTearDown(() async {
      for (final barrier in _barriers) {
        barrier.release();
      }

      try {
        await Future.wait<void>(_checkedOperations).timeout(_watchdog);
      } finally {
        dio.close(force: true);
        api.sessionTokens.dispose();
      }
    });
  }

  final storage = _MemoryStorage();
  final adapter = _RecordingAdapter();

  late final Dio dio;
  late final ApiClient api;

  Future<void> Function(int version)? renewalStep;
  int renewalCalls = 0;

  final _barriers = <_Barrier>[];
  final _checkedOperations = <Future<void>>[];

  Future<LogoutCredentialSnapshot> seed(SessionTokenPair pair) async {
    // Models a pair already validated by Django in the real application.
    final version = api.sessionTokens.beginLifecycle();

    await api.sessionTokens.commitValidatedSession(version, pair);

    final captured = api.sessionTokens.captureCredentialsForLogout(
      version: version,
      expectedUserId: pair.validatedUserId!,
    );

    if (captured == null) {
      throw StateError('Fixture could not capture accepted credentials.');
    }

    return captured;
  }

  Future<Response<dynamic>> logout(LogoutCredentialSnapshot credentials) {
    return api.logoutWithCapturedCredentials(credentials).timeout(_watchdog);
  }

  _Barrier barrier() {
    final result = _Barrier();
    _barriers.add(result);
    return result;
  }

  Future<void> succeeds(FutureOr<void> Function() action) {
    final result = expectLater(Future<void>.sync(action), completes);

    _checkedOperations.add(result);
    return result;
  }

  Future<void> fails(
    FutureOr<dynamic> Function() action,
    Matcher errorMatcher,
  ) {
    final result = expectLater(
      Future<dynamic>.sync(action),
      throwsA(errorMatcher),
    );

    _checkedOperations.add(result);
    return result;
  }

  Future<void> waitFor(_Barrier barrier, Future<void> watchedOperation) {
    return Future.any<void>([
      barrier.reached,
      watchedOperation.then<void>((_) {
        throw StateError('The watched operation completed before its barrier.');
      }),
    ]).timeout(_watchdog);
  }

  List<_Call> get logoutCalls => adapter.calls
      .where((call) => call.uri.path == ApiConfig.logoutEndpoint)
      .toList();

  List<_Call> get meCalls => adapter.calls
      .where((call) => call.uri.path == ApiConfig.meEndpoint)
      .toList();
}

void _expectLogoutRequest(_Call call, LogoutCredentialSnapshot captured) {
  expect(call.method, 'POST');
  expect(call.uri, _logoutUri);
  expect(call.uri.userInfo, isEmpty);
  expect(call.uri.hasQuery, isFalse);
  expect(call.uri.hasFragment, isFalse);

  expect(call.authorizationValues, ['Bearer ${captured.accessToken}']);

  // This checks serialized request bytes, not only options.data.
  expect(call.jsonBody, {'refresh': captured.refreshToken});
  expect(call.contentType, Headers.jsonContentType);
  expect(call.responseType, ResponseType.json);
}

void _expectNoRenewal(_Harness h) {
  expect(h.renewalCalls, 0);
  expect(
    h.adapter.calls.where(
      (call) => call.uri.path == ApiConfig.tokenRefreshEndpoint,
    ),
    isEmpty,
  );
}

void main() {
  group('secure logout request contract', () {
    test(
      'sends the exact POST, captured Bearer token, and JSON refresh',
      () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);

        final response = await h.logout(captured);

        expect(response.statusCode, 200);
        expect(response.data, {'message': 'Logout successful.'});
        expect(h.adapter.calls, hasLength(1));

        _expectLogoutRequest(h.logoutCalls.single, captured);
        _expectNoRenewal(h);

        for (final description in h.logoutCalls.single.extraDescriptions) {
          _expectNoSecrets(description);
        }
      },
    );

    test('HTTP 200 does not require a particular display message', () async {
      final h = _Harness();
      final captured = await h.seed(_pairA);

      h.adapter.respond = (_, _) => _json(200, {});

      final response = await h.logout(captured);

      expect(response.statusCode, 200);
      expect(response.data, isEmpty);
      expect(h.logoutCalls, hasLength(1));
      _expectNoRenewal(h);
    });

    for (final clearLocalCredentials in [false, true]) {
      final label = clearLocalCredentials ? 'verified cleanup' : 'invalidation';

      test(
        'captured credentials work after $label without storage access',
        () async {
          final h = _Harness();
          final captured = await h.seed(_pairA);

          final closingVersion = h.api.sessionTokens.beginLifecycle();

          if (clearLocalCredentials) {
            expect(
              await h.api.sessionTokens.clearCredentials(closingVersion),
              isTrue,
            );
          }

          final before = List<String>.of(h.storage.operations);
          final accessBefore = h.storage.access;
          final refreshBefore = h.storage.refresh;
          final markerBefore = h.storage.marker;

          h.storage.denyOperations = true;

          final response = await h.logout(captured);

          expect(response.statusCode, 200);
          _expectLogoutRequest(h.logoutCalls.single, captured);

          expect(h.storage.operations, before);
          expect(h.storage.access, accessBefore);
          expect(h.storage.refresh, refreshBefore);
          expect(h.storage.marker, markerBefore);

          expect(h.api.sessionTokens.activeTokens, isNull);
          expect(h.api.sessionTokens.version, closingVersion);
          _expectNoRenewal(h);
        },
      );
    }

    test(
      'A logout cannot borrow B credentials or alter the B session',
      () async {
        final h = _Harness();

        final capturedA = await h.seed(_pairA);
        await h.seed(_pairB);

        final versionB = h.api.sessionTokens.version;
        final revisionB =
            h.api.sessionTokens.activeCredentialSnapshot!.revision;
        final before = List<String>.of(h.storage.operations);

        h.storage.denyOperations = true;

        expect((await h.logout(capturedA)).statusCode, 200);

        _expectLogoutRequest(h.logoutCalls.single, capturedA);

        expect(h.api.sessionTokens.version, versionB);
        expect(
          h.api.sessionTokens.activeCredentialSnapshot!.revision,
          revisionB,
        );
        expect(h.api.sessionTokens.activeTokens, same(_pairB));
        expect(h.storage.operations, before);

        // Ordinary protected requests must still use B.
        expect(
          (await h.api.get(ApiConfig.meEndpoint).timeout(_watchdog)).statusCode,
          200,
        );

        expect(h.meCalls.single.authorizationValues, ['Bearer $_accessB']);
        expect(h.storage.operations, before);
        _expectNoRenewal(h);
      },
    );

    test('late A logout completion cannot modify a newer B session', () async {
      final h = _Harness();
      final capturedA = await h.seed(_pairA);
      final responsePause = h.barrier();

      h.adapter.respond = (_, call) async {
        if (call.uri.path == ApiConfig.logoutEndpoint) {
          await responsePause.pause();
        }

        return _json(200, {'message': 'Logout successful.'});
      };

      final logoutOperation = h.succeeds(() async {
        expect((await h.logout(capturedA)).statusCode, 200);
      });

      await h.waitFor(responsePause, logoutOperation);

      await h.seed(_pairB);

      final versionB = h.api.sessionTokens.version;
      final revisionB = h.api.sessionTokens.activeCredentialSnapshot!.revision;

      responsePause.release();
      await logoutOperation;

      _expectLogoutRequest(h.logoutCalls.single, capturedA);

      expect(h.api.sessionTokens.version, versionB);
      expect(h.api.sessionTokens.activeCredentialSnapshot!.revision, revisionB);
      expect(h.api.sessionTokens.activeTokens, same(_pairB));
      expect(h.storage.access, _accessB);
      expect(h.storage.refresh, _refreshB);
      _expectNoRenewal(h);
    });

    test('logout timeout and redirect policy override Dio defaults', () async {
      final h = _Harness();
      final captured = await h.seed(_pairA);

      await h.logout(captured);

      final call = h.logoutCalls.single;

      expect(call.connectTimeout, const Duration(seconds: 5));
      expect(call.sendTimeout, const Duration(seconds: 5));
      expect(call.receiveTimeout, const Duration(seconds: 10));
      expect(call.followRedirects, isFalse);
      expect(call.maxRedirects, 0);

      expect(call.accepts200, isTrue);
      expect(call.accepts400, isFalse);
      expect(call.accepts401, isFalse);
      expect(call.accepts204, isFalse);

      // Per-request policy must not change general API configuration.
      expect(h.dio.options.connectTimeout, ApiConfig.connectTimeout);
      expect(h.dio.options.sendTimeout, ApiConfig.sendTimeout);
      expect(h.dio.options.receiveTimeout, ApiConfig.receiveTimeout);
    });
  });

  group('secure logout bypasses runtime renewal', () {
    test(
      'logout completes while an actual ApiClient renewal gate is held',
      () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);
        final renewalPause = h.barrier();

        var renewalFinished = false;

        h.renewalStep = (version) async {
          await renewalPause.pause();

          // Simulate an accepted same-user renewal. AuthService's
          // validation logic is tested in its existing dedicated tests.
          await h.api.sessionTokens.commitValidatedSession(
            version,
            _renewedPairA,
          );

          renewalFinished = true;
        };

        h.adapter.respond = (_, call) {
          if (call.uri.path == ApiConfig.meEndpoint &&
              call.authorizationValues.single == 'Bearer $_accessA') {
            return _json(401, {'detail': 'Access token expired.'});
          }

          return _json(200, {'message': 'Fixture success.'});
        };

        final protectedRead = h.succeeds(() async {
          expect((await h.api.get(ApiConfig.meEndpoint)).statusCode, 200);
        });

        await h.waitFor(renewalPause, protectedRead);

        expect(h.renewalCalls, 1);
        expect(renewalFinished, isFalse);
        expect(h.meCalls, hasLength(1));

        final beforeLogout = List<String>.of(h.storage.operations);

        final response = await h.logout(captured);

        expect(response.statusCode, 200);
        expect(renewalPause.isReleased, isFalse);
        expect(renewalFinished, isFalse);
        expect(h.renewalCalls, 1);
        expect(h.meCalls, hasLength(1));
        expect(h.logoutCalls, hasLength(1));
        expect(h.storage.operations, beforeLogout);

        _expectLogoutRequest(h.logoutCalls.single, captured);

        renewalPause.release();
        await protectedRead;

        expect(renewalFinished, isTrue);
        expect(h.renewalCalls, 1);
        expect(h.meCalls, hasLength(2));
        expect(h.meCalls.last.authorizationValues, ['Bearer $_renewedAccessA']);
        expect(h.logoutCalls, hasLength(1));
      },
    );
  });

  group('secure logout HTTP outcomes', () {
    for (final status in [400, 401, 403, 429, 500, 502, 503, 504]) {
      test('HTTP $status preserves status without refresh or replay', () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);
        final version = h.api.sessionTokens.version;
        final revision = h.api.sessionTokens.activeCredentialSnapshot!.revision;
        final before = List<String>.of(h.storage.operations);

        h.adapter.respond = (_, _) => _json(status, {
          'detail': status == 401
              ? 'Token is invalid or expired.'
              : 'Simulated logout rejection.',
        });

        final error = await _captureApiError(() => h.logout(captured));

        expect(error, _apiError(status));
        _expectNoSecrets(error.toString());

        expect(h.adapter.calls, hasLength(1));
        _expectLogoutRequest(h.logoutCalls.single, captured);
        _expectNoRenewal(h);

        expect(h.storage.operations, before);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);
        expect(h.api.sessionTokens.version, version);
        expect(
          h.api.sessionTokens.activeCredentialSnapshot!.revision,
          revision,
        );
      });
    }

    for (final status in [201, 202, 204, 206]) {
      test('HTTP $status is not confirmed logout success', () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);

        h.adapter.respond = (_, _) => ResponseBody.fromString('', status);

        final error = await _captureApiError(() => h.logout(captured));

        expect(error, _apiError(status));
        expect(h.logoutCalls, hasLength(1));
        _expectNoRenewal(h);
      });
    }

    for (final status in [400, 401, 204, 500]) {
      test(
        'permissive injected validation cannot accept HTTP $status',
        () async {
          final h = _Harness(acceptAllStatuses: true);
          final captured = await h.seed(_pairA);

          h.adapter.respond = (_, _) =>
              _json(status, {'detail': 'Simulated unsuccessful logout.'});

          final error = await _captureApiError(() => h.logout(captured));

          expect(error, _apiError(status));
          expect(h.logoutCalls.single.accepts400, isFalse);
          expect(h.logoutCalls.single.accepts401, isFalse);
          expect(h.logoutCalls.single.accepts204, isFalse);
          expect(h.adapter.calls, hasLength(1));
          _expectNoRenewal(h);
        },
      );
    }

    test(
      'response interceptor resolution cannot bypass final status check',
      () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);

        h.adapter.respond = (_, _) => _json(400, {
          'refresh': ['Invalid or expired refresh token.'],
        });

        // Deliberately resolve Dio's HTTP error as a Response.
        // The public logout method must still reject its status.
        h.dio.interceptors.add(
          InterceptorsWrapper(
            onError: (error, handler) {
              final response = error.response;

              if (response != null) {
                handler.resolve(response);
              } else {
                handler.next(error);
              }
            },
          ),
        );

        final error = await _captureApiError(() => h.logout(captured));

        expect(error, _apiError(400));
        expect(error.userMessage, 'The server could not confirm logout.');
        expect(error.fieldErrors, isEmpty);
        expect(h.logoutCalls, hasLength(1));
        _expectNoRenewal(h);
      },
    );
  });

  group('secure logout network outcomes', () {
    const failures = <DioExceptionType, String>{
      DioExceptionType.connectionTimeout:
          'The request timed out. Please try again.',
      DioExceptionType.sendTimeout: 'The request timed out. Please try again.',
      DioExceptionType.receiveTimeout:
          'The request timed out. Please try again.',
      DioExceptionType.transformTimeout:
          'The request timed out. Please try again.',
      DioExceptionType.connectionError: 'Unable to connect. Please try again.',
    };

    for (final entry in failures.entries) {
      test('${entry.key} maps safely without retry or cleanup', () async {
        final h = _Harness();
        final captured = await h.seed(_pairA);
        final before = List<String>.of(h.storage.operations);

        h.adapter.respond = (options, _) {
          throw DioException(
            requestOptions: options,
            type: entry.key,
            message: 'Sensitive fixture detail: $_accessA $_refreshA',
            error: StateError('Sensitive fixture cause: $_accessA $_refreshA'),
          );
        };

        final error = await _captureApiError(() => h.logout(captured));

        expect(error, _apiError(null, message: entry.value));
        _expectNoSecrets(error.toString());
        _expectNoSecrets(error.fieldErrors.toString());

        expect(h.logoutCalls, hasLength(1));
        expect(h.storage.operations, before);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);
        _expectNoRenewal(h);
      });
    }

    for (final status in [301, 302, 303, 307, 308]) {
      test(
        'HTTP $status redirect is rejected without a second dispatch',
        () async {
          final h = _Harness();
          final captured = await h.seed(_pairA);

          h.adapter.respond = (_, _) => _json(
            status,
            {'detail': 'Redirect is not logout confirmation.'},
            headers: {
              'location': ['https://foreign.invalid/api/auth/logout/'],
            },
          );

          final error = await _captureApiError(() => h.logout(captured));

          expect(error, _apiError(status));
          expect(h.adapter.calls, hasLength(1));
          expect(h.logoutCalls.single.followRedirects, isFalse);
          expect(h.logoutCalls.single.maxRedirects, 0);
          _expectLogoutRequest(h.logoutCalls.single, captured);
          _expectNoRenewal(h);
        },
      );
    }
  });

  group('secure logout request isolation', () {
    for (final headerName in [
      'Authorization',
      'authorization',
      'AUTHORIZATION',
      'aUtHoRiZaTiOn',
    ]) {
      test(
        'stale $headerName cannot replace or duplicate captured auth',
        () async {
          final h = _Harness(
            defaultHeaders: {headerName: 'Bearer $_staleAccess'},
          );

          final captured = await h.seed(_pairA);

          await h.logout(captured);

          _expectLogoutRequest(h.logoutCalls.single, captured);
          expect(h.logoutCalls.single.authorizationValues, [
            'Bearer $_accessA',
          ]);

          // Request preparation must not rewrite the injected defaults.
          final defaultAuthValues = h.dio.options.headers.entries
              .where((entry) => entry.key.toLowerCase() == 'authorization')
              .map((entry) => entry.value.toString())
              .toList();

          expect(defaultAuthValues, ['Bearer $_staleAccess']);
        },
      );
    }

    final mutations = <String, void Function(RequestOptions)>{
      'foreign host': (options) {
        options.path = _logoutUri.replace(host: 'foreign.invalid').toString();
      },
      'different port': (options) {
        final port = _logoutUri.port == 65535 ? 65534 : _logoutUri.port + 1;

        options.path = _logoutUri.replace(port: port).toString();
      },
      'userinfo': (options) {
        options.path = _logoutUri.replace(userInfo: 'fixture-user').toString();
      },
      'different path': (options) {
        options.path = _logoutUri
            .replace(path: ApiConfig.meEndpoint)
            .toString();
      },
      'query': (options) {
        options.queryParameters['unexpected'] = 'fixture';
      },
      'fragment': (options) {
        options.path = _logoutUri.replace(fragment: 'fixture').toString();
      },
      'GET method': (options) {
        options.method = 'GET';
      },
    };

    for (final entry in mutations.entries) {
      test('${entry.key} modification is rejected before dispatch', () async {
        Object? bodyBeforePolicy;
        List<String>? authBeforePolicy;

        final h = _Harness(
          beforeClient: (options) {
            bodyBeforePolicy = options.data;
            authBeforePolicy = options.headers.entries
                .where((item) => item.key.toLowerCase() == 'authorization')
                .map((item) => item.value.toString())
                .toList();

            entry.value(options);
          },
        );

        final captured = await h.seed(_pairA);
        final before = List<String>.of(h.storage.operations);

        final error = await _captureApiError(() => h.logout(captured));

        expect(error, isA<ApiException>());
        _expectNoSecrets(error.toString());

        expect(authBeforePolicy, isEmpty);
        expect(bodyBeforePolicy, isNull);
        expect(h.adapter.calls, isEmpty);
        expect(h.storage.operations, before);
        _expectNoRenewal(h);
      });
    }

    test('foreign injected base URL cannot redirect fixed logout', () async {
      final h = _Harness(injectedBaseUrl: 'https://foreign.invalid/injected/');

      final captured = await h.seed(_pairA);

      expect((await h.logout(captured)).statusCode, 200);

      expect(h.adapter.calls, hasLength(1));
      _expectLogoutRequest(h.logoutCalls.single, captured);
      _expectNoRenewal(h);
    });

    test('consumed options cannot dispatch logout again', () async {
      final h = _Harness();
      final captured = await h.seed(_pairA);

      await h.logout(captured);

      final originalCall = h.logoutCalls.single;
      final consumedOptions = h.adapter.rawRequests.single;

      // A newer session must not be substituted during redispatch.
      await h.seed(_pairB);
      final versionB = h.api.sessionTokens.version;

      await h.fails(
        () => h.dio.fetch<dynamic>(consumedOptions),
        isA<DioException>().having(
          (error) => error.error,
          'underlying cause',
          isA<ApiException>().having(
            (error) => error.userMessage,
            'userMessage',
            'The captured logout request has already been dispatched.',
          ),
        ),
      );

      expect(h.adapter.calls, hasLength(1));
      _expectLogoutRequest(originalCall, captured);

      expect(h.api.sessionTokens.version, versionB);
      expect(h.api.sessionTokens.activeTokens, same(_pairB));
      expect(h.storage.access, _accessB);
      expect(h.storage.refresh, _refreshB);
      _expectNoRenewal(h);
    });

    for (final lineBreak in ['\r', '\n']) {
      final label = lineBreak == '\r' ? 'CR' : 'LF';

      test(
        'captured access containing $label is rejected without dispatch',
        () async {
          final h = _Harness();

          final malformed = SessionTokenPair(
            accessToken: 'fixture-malformed${lineBreak}access',
            refreshToken: _refreshA,
            validatedUserId: 1,
          );

          final captured = await h.seed(malformed);
          final before = List<String>.of(h.storage.operations);

          final error = await _captureApiError(() => h.logout(captured));

          expect(
            error.userMessage,
            'The captured logout credentials are incomplete or invalid.',
          );
          expect(error.toString(), isNot(contains(malformed.accessToken)));

          expect(h.adapter.calls, isEmpty);
          expect(h.storage.operations, before);
          _expectNoRenewal(h);
        },
      );
    }
  });

  group('secure logout diagnostics and privacy', () {
    test(
      'diagnostics and mapped network errors do not print credentials',
      () async {
        final messages = <String>[];
        final previousDebugPrint = debugPrint;

        debugPrint = (String? message, {int? wrapWidth}) {
          messages.add(message ?? '');
        };

        addTearDown(() {
          debugPrint = previousDebugPrint;
        });

        final h = _Harness();
        final captured = await h.seed(_pairA);

        h.adapter.respond = (options, _) {
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            message: 'Bearer $_accessA; refresh=$_refreshA',
            error: StateError(
              'Sensitive low-level fixture: $_accessA $_refreshA',
            ),
          );
        };

        final error = await _captureApiError(() => h.logout(captured));

        expect(
          error,
          _apiError(null, message: 'Unable to connect. Please try again.'),
        );

        expect(
          messages.any((message) => message.contains('API diagnostic:')),
          isTrue,
        );

        _expectNoSecrets(messages.join('\n'));
        _expectNoSecrets(error.toString());
        _expectNoSecrets(error.fieldErrors.toString());
        _expectNoSecrets(captured.toString());

        for (final description in h.logoutCalls.single.extraDescriptions) {
          _expectNoSecrets(description);
        }
      },
    );

    test('backend-echoed credentials must not appear in logout errors '
        '(known production gap)', () async {
      final h = _Harness();
      final captured = await h.seed(_pairA);

      h.adapter.respond = (_, _) => _json(400, {
        'detail': 'Rejected refresh credential: $_refreshA',
        'refresh': ['Rejected submitted value: $_refreshA'],
      });

      final error = await _captureApiError(() => h.logout(captured));

      expect(error.statusCode, 400);

      // Intentionally unskipped and not weakened:
      // current source inspection predicts these privacy assertions
      // fail because backend strings are forwarded without redaction.
      _expectNoSecrets(error.userMessage);
      _expectNoSecrets(error.toString());
      _expectNoSecrets(error.fieldErrors.toString());

      expect(h.logoutCalls, hasLength(1));
      _expectNoRenewal(h);
    });
  });
}
