import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

// Deliberately invalid credential labels, not JWTs.
const _oldAccess = 'fixture-account-a-old-access';
const _newAccess = 'fixture-account-a-new-access';
const _refreshA = 'fixture-account-a-refresh';
const _accessB = 'fixture-account-b-access';
const _refreshB = 'fixture-account-b-refresh';

const _watchdog = Duration(seconds: 5);

Map<String, dynamic> _user(int id) {
  return {
    'id': id,
    'username': 'fictional_user_$id',
    'email': 'user$id@example.test',
    'role': 'driver',
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': null,
  };
}

ResponseBody _json(int status, Object? body) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
}

ResponseBody _unauthorized() {
  return _json(401, {'detail': 'Access token expired.'});
}

Matcher _apiFailure(int? status) {
  return throwsA(
    isA<ApiException>().having(
      (error) => error.statusCode,
      'statusCode',
      status,
    ),
  );
}

class _Gate {
  _Gate() {
    // Release blocked work if an assertion fails before finish().
    addTearDown(finish);
  }

  final _entered = Completer<void>();
  final _release = Completer<void>();

  Future<void> get reached => _entered.future.timeout(_watchdog);

  Future<void> pause() {
    if (!_entered.isCompleted) {
      _entered.complete();
    }

    return _release.future;
  }

  void finish() {
    if (!_release.isCompleted) {
      _release.complete();
    }
  }
}

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;
  int clearCalls = 0;

  _Gate? pauseAccessWrite;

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
    final gate = pauseAccessWrite;
    pauseAccessWrite = null;

    if (gate != null) {
      await gate.pause();
    }

    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    access = null;
    refresh = null;
  }
}

// Capture public request values at dispatch time. Do not retain the
// mutable private session context from RequestOptions.extra.
class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      path = options.uri.path,
      headers = Map<String, dynamic>.from(options.headers),
      query = Map<String, dynamic>.from(options.queryParameters),
      data = options.data,
      followRedirects = options.followRedirects,
      receiveTimeout = options.receiveTimeout;

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Map<String, dynamic> query;
  final Object? data;
  final bool followRedirects;
  final Duration? receiveTimeout;

  List<String> get authorizationValues {
    return headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();
  }

  String? get authorization {
    final values = authorizationValues;
    return values.isEmpty ? null : values.single;
  }
}

typedef _Responder = FutureOr<ResponseBody> Function(
  RequestOptions options,
  _Call call,
);

class _RecordingAdapter implements HttpClientAdapter {
  final calls = <_Call>[];
  late _Responder respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final call = _Call(options);
    calls.add(call);

    return await respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({String? staleHeaderName}) {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        headers: {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
          'X-Fixture': 'preserve-me',
          ?staleHeaderName: 'Bearer stale-fixture-credential',
        },
      ),
    );

    adapter.respond = defaultReply;
    dio.httpClientAdapter = adapter;

    // Observe arrival before ApiClient's waiting interceptor.
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final probe = options.queryParameters['probe'];

          if (probe is String) {
            final arrived = _arrivals.putIfAbsent(
              probe,
              () => Completer<void>(),
            );

            if (!arrived.isCompleted) {
              arrived.complete();
            }
          }

          handler.next(options);
        },
      ),
    );

    api = ApiClient(storage, dio: dio);
    auth = AuthService(api, storage);

    api.setRuntimeRenewalCallback(({required int version}) async {
      renewalCalls++;

      final tokens = api.sessionTokens.activeTokens;

      if (tokens == null) {
        throw const SessionStorageException();
      }

      // Use the actual shared refresh implementation.
      // Controller-specific state and cleanup are tested separately.
      await auth.refreshAndValidateSession(
        version: version,
        refreshToken: tokens.refreshToken,
        expectedUserId: 1,
      );
    });

    addTearDown(() => dio.close(force: true));
  }

  final storage = _MemoryStorage();
  final adapter = _RecordingAdapter();
  final _arrivals = <String, Completer<void>>{};

  late final Dio dio;
  late final ApiClient api;
  late final AuthService auth;

  int renewalCalls = 0;

  Future<int> seed({
    String access = _oldAccess,
    String refresh = _refreshA,
    int userId = 1,
  }) async {
    // Models credentials accepted by an earlier validated login.
    // Account A is user 1; Account B callers explicitly supply user 2.
    final version = api.sessionTokens.beginLifecycle();

    await api.sessionTokens.commitValidatedSession(
      version,
      SessionTokenPair(
        accessToken: access,
        refreshToken: refresh,
        validatedUserId: userId,
      ),
    );

    return version;
  }

  Future<Response<dynamic>> read(
    String probe, {
    String path = ApiConfig.meEndpoint,
    Map<String, dynamic> parameters = const {},
  }) {
    return api.get(path, queryParameters: {'probe': probe, ...parameters});
  }

  Future<void> arrived(String probe) {
    return _arrivals
        .putIfAbsent(probe, () => Completer<void>())
        .future
        .timeout(_watchdog);
  }

  // A public request can complete while protected work is waiting.
  // This is a pipeline synchronization witness, not a time delay.
  Future<void> publicWitness() async {
    final response = await api.get(ApiConfig.healthEndpoint);
    expect(response.statusCode, 200);
  }

  List<_Call> forProbe(String probe) {
    return adapter.calls.where((call) => call.query['probe'] == probe).toList();
  }

  List<_Call> get refreshCalls {
    return adapter.calls
        .where(
          (call) =>
              call.method == 'POST' &&
              call.path == ApiConfig.tokenRefreshEndpoint,
        )
        .toList();
  }

  List<_Call> get validationCalls {
    return adapter.calls
        .where(
          (call) =>
              call.method == 'GET' &&
              call.path == ApiConfig.meEndpoint &&
              !call.query.containsKey('probe'),
        )
        .toList();
  }

  ResponseBody defaultReply(RequestOptions options, _Call call) {
    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      return _json(200, {'access': _newAccess});
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      if (call.authorization == 'Bearer $_newAccess') {
        return _json(200, _user(1));
      }

      if (call.authorization == 'Bearer $_accessB') {
        return _json(200, _user(2));
      }

      return _unauthorized();
    }

    if (call.path == ApiConfig.healthEndpoint) {
      return _json(200, {'status': 'ok'});
    }

    return _json(200, {'ok': true});
  }
}

void main() {
  group('Runtime JWT refresh', () {
    test('allowlisted authenticated GET renews and replays once', () async {
      final h = _Harness();
      final version = await h.seed();
      final before = h.api.sessionTokens.activeCredentialSnapshot!;

      expect(ApiConfig.isAutoRefreshGetEndpoint(ApiConfig.meEndpoint), isTrue);

      final response = await h.read(
        'target',
        parameters: {'page': 2, 'search': 'battery'},
      );

      expect(response.statusCode, 200);
      expect(h.renewalCalls, 1);
      expect(h.refreshCalls.length, 1);
      expect(h.validationCalls.length, 1);

      final reads = h.forProbe('target');
      expect(reads.length, 2);
      expect(reads.map((call) => call.authorization).toList(), [
        'Bearer $_oldAccess',
        'Bearer $_newAccess',
      ]);

      for (final call in reads) {
        expect(call.method, 'GET');
        expect(call.query, {'probe': 'target', 'page': 2, 'search': 'battery'});
        expect(call.headers['X-Fixture'], 'preserve-me');
        expect(call.receiveTimeout, ApiConfig.receiveTimeout);
        expect(call.followRedirects, isFalse);
      }

      expect(h.refreshCalls.single.authorization, isNull);
      expect(h.refreshCalls.single.data, {'refresh': _refreshA});
      expect(h.validationCalls.single.authorization, 'Bearer $_newAccess');

      final after = h.api.sessionTokens.activeCredentialSnapshot!;
      expect(after.lifecycleVersion, version);
      expect(after.revision, greaterThan(before.revision));
      expect(h.storage.clearCalls, 0);
      expect(h.storage.marker, isFalse);
    });

    test('a second GET 401 never starts a second renewal', () async {
      final h = _Harness();
      await h.seed();

      h.adapter.respond = (options, call) {
        if (call.query['probe'] == 'target') {
          return _unauthorized();
        }

        return h.defaultReply(options, call);
      };

      await expectLater(h.read('target'), _apiFailure(401));

      expect(h.forProbe('target').length, 2);
      expect(h.renewalCalls, 1);
      expect(h.refreshCalls.length, 1);
      expect(h.validationCalls.length, 1);
      expect(h.storage.clearCalls, 0);
    });

    for (final method in ['POST', 'PATCH', 'DELETE']) {
      test('$method 401 is never renewed or replayed', () async {
        final h = _Harness();
        await h.seed();

        h.adapter.respond = (options, call) => _unauthorized();

        final senders = <String, Future<Response<dynamic>> Function()>{
          'POST': () =>
              h.api.post(ApiConfig.meEndpoint, data: {'fixture': true}),
          'PATCH': () =>
              h.api.patch(ApiConfig.meEndpoint, data: {'fixture': true}),
          'DELETE': () =>
              h.api.delete(ApiConfig.meEndpoint, data: {'fixture': true}),
        };

        await expectLater(senders[method]!(), _apiFailure(401));

        expect(h.adapter.calls.length, 1);
        expect(h.adapter.calls.single.method, method);
        expect(h.renewalCalls, 0);
        expect(h.refreshCalls, isEmpty);
      });
    }

    test('non-allowlisted protected GET is not renewed', () async {
      final h = _Harness();
      await h.seed();

      const path = '/api/fixture/not-allowlisted/';
      expect(ApiConfig.isAutoRefreshGetEndpoint(path), isFalse);

      h.adapter.respond = (options, call) => _unauthorized();

      await expectLater(h.read('not-allowed', path: path), _apiFailure(401));

      expect(h.forProbe('not-allowed').length, 1);
      expect(h.renewalCalls, 0);
      expect(h.refreshCalls, isEmpty);
    });

    test('stored but unaccepted credentials do not trigger renewal', () async {
      final h = _Harness();

      h.storage.access = _oldAccess;
      h.storage.refresh = _refreshA;

      await expectLater(h.read('anonymous'), _apiFailure(401));

      expect(h.forProbe('anonymous').length, 1);
      expect(h.forProbe('anonymous').single.authorization, isNull);
      expect(h.renewalCalls, 0);
      expect(h.api.sessionTokens.activeTokens, isNull);
      expect(h.storage.clearCalls, 0);
    });

    test('public endpoint 401s never trigger general renewal', () async {
      final h = _Harness(staleHeaderName: 'Authorization');
      await h.seed();

      h.adapter.respond = (options, call) => _unauthorized();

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
        expect(ApiConfig.isPublicEndpoint(path), isTrue);

        final request = path == ApiConfig.healthEndpoint
            ? h.api.get(path)
            : h.api.post(path, data: {'fixture': true});

        await expectLater(request, _apiFailure(401));
      }

      expect(h.adapter.calls.length, publicPaths.length);
      expect(h.renewalCalls, 0);

      for (final call in h.adapter.calls) {
        expect(call.authorizationValues, isEmpty);
      }
    });

    test('staged identity-validation 401 never renews', () async {
      final h = _Harness(staleHeaderName: 'AUTHORIZATION');
      await h.seed();

      h.adapter.respond = (options, call) => _unauthorized();

      await expectLater(
        h.api.getWithAccessToken(
          ApiConfig.meEndpoint,
          accessToken: 'fixture-staged-access',
        ),
        _apiFailure(401),
      );

      expect(h.adapter.calls.length, 1);
      expect(h.adapter.calls.single.authorizationValues, [
        'Bearer fixture-staged-access',
      ]);
      expect(h.renewalCalls, 0);
      expect(h.refreshCalls, isEmpty);
      expect(h.api.sessionTokens.activeTokens?.accessToken, _oldAccess);
    });

    test('concurrent original 401s share one renewal', () async {
      final h = _Harness();
      await h.seed();

      final originals = _Gate();
      final refresh = _Gate();
      final bothOriginalsArrived = Completer<void>();
      var oldReadCount = 0;

      h.adapter.respond = (options, call) async {
        if (call.path == ApiConfig.tokenRefreshEndpoint) {
          await refresh.pause();
          return h.defaultReply(options, call);
        }

        if (call.path == ApiConfig.meEndpoint &&
            call.authorization == 'Bearer $_oldAccess') {
          oldReadCount++;

          if (oldReadCount == 2) {
            bothOriginalsArrived.complete();
          }

          await originals.pause();
          return _unauthorized();
        }

        return h.defaultReply(options, call);
      };

      final results = Future.wait([h.read('parallel-a'), h.read('parallel-b')]);

      await bothOriginalsArrived.future.timeout(_watchdog);
      originals.finish();

      await refresh.reached;
      await h.publicWitness();

      expect(h.renewalCalls, 1);
      expect(h.refreshCalls.length, 1);

      refresh.finish();

      final responses = await results;
      expect(responses.map((response) => response.statusCode), [200, 200]);
      expect(h.forProbe('parallel-a').length, 2);
      expect(h.forProbe('parallel-b').length, 2);
      expect(h.renewalCalls, 1);
      expect(h.refreshCalls.length, 1);
      expect(h.validationCalls.length, 1);
    });

    test('late old-revision 401 reuses already renewed credentials', () async {
      final h = _Harness();
      await h.seed();

      final late = _Gate();

      h.adapter.respond = (options, call) async {
        if (call.query['probe'] == 'late' &&
            call.authorization == 'Bearer $_oldAccess') {
          await late.pause();
          return _unauthorized();
        }

        return h.defaultReply(options, call);
      };

      final lateResult = h.read('late');
      await late.reached;

      final fastResult = await h.read('fast');
      expect(fastResult.statusCode, 200);
      expect(h.renewalCalls, 1);

      late.finish();

      expect((await lateResult).statusCode, 200);
      expect(h.forProbe('late').length, 2);
      expect(h.forProbe('late').last.authorization, 'Bearer $_newAccess');
      expect(h.renewalCalls, 1);
      expect(h.refreshCalls.length, 1);
    });

    test('protected reads and writes arriving during renewal wait', () async {
      final h = _Harness();
      await h.seed();

      final refresh = _Gate();

      h.adapter.respond = (options, call) async {
        if (call.path == ApiConfig.tokenRefreshEndpoint) {
          await refresh.pause();
        }

        return h.defaultReply(options, call);
      };

      final trigger = h.read('trigger');
      await refresh.reached;

      final waitingRead = h.read('waiting');

      final waitingWrite = h.api.post(
        '/api/fixture/write/',
        data: {'fixture': true},
      );

      await h.arrived('waiting');
      await h.publicWitness();

      expect(h.forProbe('waiting'), isEmpty);
      expect(
        h.adapter.calls.where((call) => call.path == '/api/fixture/write/'),
        isEmpty,
      );

      // Staged /me/ must also bypass the pending renewal gate.
      final staged = await h.api
          .getWithAccessToken(ApiConfig.meEndpoint, accessToken: _newAccess)
          .timeout(_watchdog);

      expect(staged.statusCode, 200);
      expect(h.renewalCalls, 1);

      refresh.finish();

      expect((await trigger).statusCode, 200);
      expect((await waitingRead).statusCode, 200);
      expect((await waitingWrite).statusCode, 200);

      expect(h.forProbe('waiting').length, 1);
      expect(h.forProbe('waiting').single.authorization, 'Bearer $_newAccess');

      final writes = h.adapter.calls
          .where((call) => call.path == '/api/fixture/write/')
          .toList();

      expect(writes.length, 1);
      expect(writes.single.authorization, 'Bearer $_newAccess');
      expect(h.refreshCalls.length, 1);
    });

    test(
      'requests also wait while accepted tokens are hidden in commit',
      () async {
        final h = _Harness();
        await h.seed();

        final commit = _Gate();
        h.storage.pauseAccessWrite = commit;

        final trigger = h.read('trigger');
        await commit.reached;

        expect(h.api.sessionTokens.activeTokens, isNull);
        expect(h.storage.marker, isTrue);

        final waiting = h.read('during-commit');

        await h.arrived('during-commit');
        await h.publicWitness();

        expect(h.forProbe('during-commit'), isEmpty);

        commit.finish();

        expect((await trigger).statusCode, 200);
        expect((await waiting).statusCode, 200);
        expect(h.forProbe('during-commit').length, 1);
        expect(
          h.forProbe('during-commit').single.authorization,
          'Bearer $_newAccess',
        );
        expect(h.renewalCalls, 1);
      },
    );

    for (final status in [429, 500, 503]) {
      test('refresh HTTP $status retains credentials without replay', () async {
        final h = _Harness();
        await h.seed();

        h.adapter.respond = (options, call) {
          if (call.path == ApiConfig.tokenRefreshEndpoint) {
            return _json(status, {'detail': 'Temporary fixture failure.'});
          }

          return h.defaultReply(options, call);
        };

        await expectLater(h.read('target'), _apiFailure(status));
        await h.publicWitness();

        expect(h.forProbe('target').length, 1);
        expect(h.renewalCalls, 1);
        expect(h.refreshCalls.length, 1);
        expect(h.validationCalls, isEmpty);
        expect(h.storage.access, _oldAccess);
        expect(h.storage.refresh, _refreshA);
        expect(h.storage.marker, isFalse);
        expect(h.storage.clearCalls, 0);
      });
    }

    for (final type in [
      DioExceptionType.connectionError,
      DioExceptionType.receiveTimeout,
    ]) {
      test('refresh $type retains credentials without replay', () async {
        final h = _Harness();
        await h.seed();

        h.adapter.respond = (options, call) {
          if (call.path == ApiConfig.tokenRefreshEndpoint) {
            throw DioException(requestOptions: options, type: type);
          }

          return h.defaultReply(options, call);
        };

        await expectLater(h.read('target'), _apiFailure(null));
        await h.publicWitness();

        expect(h.forProbe('target').length, 1);
        expect(h.renewalCalls, 1);
        expect(h.refreshCalls.length, 1);
        expect(h.storage.access, _oldAccess);
        expect(h.storage.refresh, _refreshA);
        expect(h.storage.marker, isFalse);
        expect(h.storage.clearCalls, 0);
      });
    }

    test(
      'waiting requests are not dispatched after temporary renewal failure',
      () async {
        final h = _Harness();
        await h.seed();

        final refresh = _Gate();

        h.adapter.respond = (options, call) async {
          if (call.path == ApiConfig.tokenRefreshEndpoint) {
            await refresh.pause();
            return _json(503, {'detail': 'Temporary fixture failure.'});
          }

          return h.defaultReply(options, call);
        };

        final triggerOutcome = expectLater(h.read('trigger'), _apiFailure(503));

        await refresh.reached;

        final waitingOutcome = expectLater(h.read('waiting'), _apiFailure(503));

        await h.arrived('waiting');
        await h.publicWitness();

        expect(h.forProbe('waiting'), isEmpty);

        refresh.finish();

        await triggerOutcome;
        await waitingOutcome;

        expect(h.forProbe('trigger').length, 1);
        expect(h.forProbe('waiting'), isEmpty);
        expect(h.renewalCalls, 1);
        expect(h.refreshCalls.length, 1);
        expect(h.storage.clearCalls, 0);
        expect(h.storage.access, _oldAccess);
        expect(h.storage.refresh, _refreshA);
      },
    );

    test(
      'old renewal and waiting requests cannot use account B credentials',
      () async {
        final h = _Harness();
        await h.seed();

        final refresh = _Gate();

        h.adapter.respond = (options, call) async {
          if (call.path == ApiConfig.tokenRefreshEndpoint) {
            await refresh.pause();
          }

          return h.defaultReply(options, call);
        };

        final triggerOutcome = expectLater(
          h.read('account-a-trigger'),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        await refresh.reached;

        final waitingOutcome = expectLater(
          h.read('account-a-waiting'),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        await h.arrived('account-a-waiting');
        await h.publicWitness();

        // Models a newer validated login. The old callback is still paused.
        final versionB = await h.seed(
          access: _accessB,
          refresh: _refreshB,
          userId: 2,
        );
        refresh.finish();

        await triggerOutcome;
        await waitingOutcome;

        expect(h.forProbe('account-a-trigger').length, 1);
        expect(h.forProbe('account-a-waiting'), isEmpty);
        expect(
          h.forProbe('account-a-trigger').single.authorization,
          'Bearer $_oldAccess',
        );

        expect(h.api.sessionTokens.version, versionB);
        expect(h.api.sessionTokens.activeTokens?.accessToken, _accessB);
        expect(h.storage.access, _accessB);
        expect(h.storage.refresh, _refreshB);
        expect(h.storage.clearCalls, 0);

        final freshB = await h.read('account-b');
        expect(freshB.statusCode, 200);
        expect(h.forProbe('account-b').length, 1);
        expect(
          h.forProbe('account-b').single.authorization,
          'Bearer $_accessB',
        );
      },
    );

    test('late successful response from old lifecycle is rejected', () async {
      final h = _Harness();
      await h.seed();

      final response = _Gate();

      h.adapter.respond = (options, call) async {
        if (call.query['probe'] == 'old-success') {
          await response.pause();
          return _json(200, _user(1));
        }

        return h.defaultReply(options, call);
      };

      final oldOutcome = expectLater(
        h.read('old-success'),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      await response.reached;
      await h.seed(access: _accessB, refresh: _refreshB, userId: 2);

      response.finish();
      await oldOutcome;

      expect(h.renewalCalls, 0);
      expect(h.storage.access, _accessB);
      expect(h.storage.refresh, _refreshB);
    });

    test('stale Authorization casing is removed throughout recovery', () async {
      for (final headerName in [
        'Authorization',
        'authorization',
        'AUTHORIZATION',
        'aUtHoRiZaTiOn',
      ]) {
        final h = _Harness(staleHeaderName: headerName);
        await h.seed();

        expect((await h.read('target')).statusCode, 200);

        final reads = h.forProbe('target');
        expect(reads.length, 2);
        expect(reads.first.authorizationValues, ['Bearer $_oldAccess']);
        expect(reads.last.authorizationValues, ['Bearer $_newAccess']);

        expect(h.refreshCalls.single.authorizationValues, isEmpty);
        expect(h.validationCalls.single.authorizationValues, [
          'Bearer $_newAccess',
        ]);

        await h.api.post(ApiConfig.registerEndpoint, data: {'fixture': true});

        final registration = h.adapter.calls.last;
        expect(registration.authorizationValues, isEmpty);
      }
    });

    test('foreign origin is rejected before reaching the adapter', () async {
      final h = _Harness(staleHeaderName: 'Authorization');
      await h.seed();

      final foreign = Uri.parse(ApiConfig.baseUrl)
          .replace(host: 'foreign.invalid', path: ApiConfig.meEndpoint);

      await expectLater(
        h.api.get(foreign.toString()),
        throwsA(isA<ApiException>()),
      );

      expect(h.adapter.calls, isEmpty);
      expect(h.renewalCalls, 0);

      await expectLater(
        h.api.getWithAccessToken(
          foreign.toString(),
          accessToken: 'fixture-staged-access',
        ),
        throwsA(isA<ApiException>()),
      );

      expect(h.adapter.calls, isEmpty);
    });
  });
}
