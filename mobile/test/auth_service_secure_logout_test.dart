import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/models/user_model.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

// Deliberately fictional labels, not JWTs or real account credentials.
const _accessA = 'fixture-account-a-access';
const _refreshA = 'fixture-account-a-refresh';
const _accessB = 'fixture-account-b-access';
const _refreshB = 'fixture-account-b-refresh';
const _expiredAccess = 'fixture-expired-access';
const _renewedAccess = 'fixture-renewed-access';
const _rotatedRefresh = 'fixture-rotated-refresh';
const _password = 'fixture-login-password';
const _backendDetail = 'fixture-private-backend-detail';
const _requestDetail = 'fixture-private-request-detail';

const _pairA = SessionTokenPair(
  accessToken: _accessA,
  refreshToken: _refreshA,
  validatedUserId: 1,
);

const _pairB = SessionTokenPair(
  accessToken: _accessB,
  refreshToken: _refreshB,
  validatedUserId: 2,
);

const _sensitiveLabels = [
  _accessA,
  _refreshA,
  _accessB,
  _refreshB,
  _expiredAccess,
  _renewedAccess,
  _rotatedRefresh,
  _password,
  _backendDetail,
  _requestDetail,
];

// A failure watchdog, not a synchronization delay or a measurement
// of production network timeout behavior.
const _watchdog = Duration(seconds: 5);

Map<String, dynamic> _user(int id, String role) {
  return {
    'id': id,
    'username': 'fictional_${role}_$id',
    'email': 'user$id@example.test',
    'role': role,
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
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

Response<dynamic> _logoutResponse(int? status, Object? body) {
  return Response<dynamic>(
    requestOptions: RequestOptions(
      method: 'POST',
      path: ApiConfig.logoutEndpoint,
      headers: {'Authorization': 'Bearer $_accessA'},
      data: {'refresh': _refreshA},
      extra: {'fixture': _requestDetail},
    ),
    statusCode: status,
    data: body,
  );
}

void _expectNoSensitiveText(String text) {
  for (final label in _sensitiveLabels) {
    expect(text, isNot(contains(label)));
  }
}

void _expectOutcome(
  RemoteLogoutResult result,
  RemoteLogoutOutcome outcome,
  int? statusCode,
) {
  expect(result.outcome, outcome);
  expect(result.statusCode, statusCode);
  expect(result.isConfirmed, outcome == RemoteLogoutOutcome.confirmed);

  _expectNoSensitiveText(result.toString());
}

// Proves that AuthService does not inspect or stringify HTTP 200 data.
class _UnreadableBody {
  @override
  String toString() {
    throw StateError('HTTP 200 body must not be inspected.');
  }
}

class _Barrier {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future;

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
  bool failClear = false;
  int clearCalls = 0;

  final operations = <String>[];

  void _record(String operation) {
    operations.add(operation);

    if (denyOperations) {
      throw StateError('Remote logout must not access secure storage.');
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
    clearCalls++;

    if (failClear) {
      throw StateError('Simulated local cleanup failure.');
    }

    access = null;
    refresh = null;
  }
}

class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      path = options.uri.path,
      headers = Map<String, dynamic>.from(options.headers);

  final String method;
  final String path;
  final Map<String, dynamic> headers;

  String? get authorization {
    final values = headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();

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

typedef _LogoutReply = FutureOr<Response<dynamic>> Function(
  LogoutCredentialSnapshot credentials,
);

class _SpyApiClient extends ApiClient {
  _SpyApiClient(super.tokenStorage, {super.dio});

  final logoutArguments = <LogoutCredentialSnapshot>[];
  final postPaths = <String>[];
  final getPaths = <String>[];
  final validatedAccessTokens = <String>[];

  _LogoutReply? logoutReply;

  @override
  Future<Response<dynamic>> logoutWithCapturedCredentials(
    LogoutCredentialSnapshot credentials,
  ) async {
    logoutArguments.add(credentials);

    final reply = logoutReply;
    if (reply != null) {
      return await reply(credentials);
    }

    return super.logoutWithCapturedCredentials(credentials);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) {
    postPaths.add(path);
    return super.post(path, data: data);
  }

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    getPaths.add(path);
    return super.get(path, queryParameters: queryParameters);
  }

  @override
  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) {
    validatedAccessTokens.add(accessToken);

    return super.getWithAccessToken(path, accessToken: accessToken);
  }
}

class _Harness {
  _Harness({int userId = 1, String role = 'driver'}) {
    loginUser = _user(userId, role);
    identityUser = Map<String, dynamic>.from(loginUser);

    loginAccess = userId == 1 ? _accessA : _accessB;
    loginRefresh = userId == 1 ? _refreshA : _refreshB;

    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
      ),
    );

    adapter.respond = _reply;
    dio.httpClientAdapter = adapter;

    api = _SpyApiClient(storage, dio: dio);
    auth = AuthService(api, storage);

    api.setRuntimeRenewalCallback(({required int version}) async {
      runtimeRenewals++;
      throw StateError('Unexpected general runtime renewal.');
    });

    addTearDown(() async {
      for (final barrier in _barriers) {
        barrier.release();
      }

      try {
        await Future.wait<void>(_checkedOperations).timeout(_watchdog);
      } finally {
        dio.close(force: true);
        tokens.dispose();
      }
    });
  }

  final storage = _MemoryStorage();
  final adapter = _RecordingAdapter();

  late final Dio dio;
  late final _SpyApiClient api;
  late final AuthService auth;

  late Map<String, dynamic> loginUser;
  late Map<String, dynamic> identityUser;

  late String loginAccess;
  late String loginRefresh;

  String renewedAccess = _renewedAccess;
  String? replacementRefresh;

  _Barrier? identityPause;

  int runtimeRenewals = 0;

  final _barriers = <_Barrier>[];
  final _checkedOperations = <Future<void>>[];

  SessionTokenCoordinator get tokens => api.sessionTokens;

  Future<ResponseBody> _reply(RequestOptions options, _Call call) async {
    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      return _json(200, {
        'access': loginAccess,
        'refresh': loginRefresh,
        'user': loginUser,
      });
    }

    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      final body = <String, dynamic>{'access': renewedAccess};

      if (replacementRefresh != null) {
        body['refresh'] = replacementRefresh;
      }

      return _json(200, body);
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      if (call.authorization == 'Bearer $_expiredAccess') {
        return _json(401, {'detail': 'Access token expired.'});
      }

      if (call.authorization != 'Bearer $loginAccess' &&
          call.authorization != 'Bearer $renewedAccess') {
        throw StateError('Unexpected fixture identity credential.');
      }

      // Preserve the identity associated with this request even if
      // the fixture later switches to another account.
      final profile = Map<String, dynamic>.from(identityUser);
      final pause = identityPause;

      if (pause != null) {
        await pause.pause();
      }

      return _json(200, profile);
    }

    if (call.method == 'POST' && call.path == ApiConfig.logoutEndpoint) {
      return _json(200, {'message': 'Logout successful.'});
    }

    if (call.method == 'POST' &&
        call.path == ApiConfig.passwordResetConfirmEndpoint) {
      return _json(200, {'message': 'Password reset successful.'});
    }

    throw StateError('Unexpected fixture endpoint.');
  }

  Future<UserModel> login() {
    return auth
        .login(email: loginUser['email'] as String, password: _password)
        .timeout(_watchdog);
  }

  Future<LogoutCredentialSnapshot> acceptFixture(SessionTokenPair pair) async {
    final version = tokens.beginLifecycle();

    await tokens.commitValidatedSession(version, pair);

    final captured = tokens.captureCredentialsForLogout(
      version: version,
      expectedUserId: pair.validatedUserId!,
    );

    if (captured == null) {
      throw StateError('Fixture failed to capture accepted credentials.');
    }

    return captured;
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
        throw StateError('The watched operation finished before its barrier.');
      }),
    ]).timeout(_watchdog);
  }
}

class _SessionObservation {
  _SessionObservation(_Harness h)
    : version = h.tokens.version,
      accepted = h.tokens.activeTokens,
      revision = h.tokens.activeCredentialSnapshot?.revision,
      access = h.storage.access,
      refresh = h.storage.refresh,
      marker = h.storage.marker,
      storageOperations = List<String>.of(h.storage.operations),
      clearCalls = h.storage.clearCalls,
      postPaths = List<String>.of(h.api.postPaths),
      getPaths = List<String>.of(h.api.getPaths),
      validations = List<String>.of(h.api.validatedAccessTokens),
      wireCalls = h.adapter.calls.length,
      runtimeRenewals = h.runtimeRenewals;

  final int version;
  final SessionTokenPair? accepted;
  final int? revision;

  final String? access;
  final String? refresh;
  final bool marker;
  final List<String> storageOperations;
  final int clearCalls;

  final List<String> postPaths;
  final List<String> getPaths;
  final List<String> validations;

  final int wireCalls;
  final int runtimeRenewals;

  void expectUnchanged(_Harness h, {int additionalWireCalls = 0}) {
    expect(h.tokens.version, version);
    expect(h.tokens.activeTokens, same(accepted));
    expect(h.tokens.activeCredentialSnapshot?.revision, revision);

    expect(h.storage.access, access);
    expect(h.storage.refresh, refresh);
    expect(h.storage.marker, marker);
    expect(h.storage.operations, storageOperations);
    expect(h.storage.clearCalls, clearCalls);

    expect(h.api.postPaths, postPaths);
    expect(h.api.getPaths, getPaths);
    expect(h.api.validatedAccessTokens, validations);

    expect(h.adapter.calls.length, wireCalls + additionalWireCalls);
    expect(h.runtimeRenewals, runtimeRenewals);
  }
}

Future<RemoteLogoutResult> _invokePureRemoteLogout(
  _Harness h,
  LogoutCredentialSnapshot captured, {
  int additionalWireCalls = 0,
}) async {
  final before = _SessionObservation(h);
  final callsBefore = h.api.logoutArguments.length;
  final previousStoragePolicy = h.storage.denyOperations;

  h.storage.denyOperations = true;

  try {
    return await h.auth.logoutRemotely(captured).timeout(_watchdog);
  } finally {
    h.storage.denyOperations = previousStoragePolicy;

    expect(h.api.logoutArguments.length, callsBefore + 1);
    expect(h.api.logoutArguments.last, same(captured));

    before.expectUnchanged(h, additionalWireCalls: additionalWireCalls);
  }
}

void _expectNotAccepted(_Harness h, int expectedUserId) {
  expect(h.tokens.activeTokens, isNull);
  expect(h.tokens.activeCredentialSnapshot, isNull);

  expect(
    h.tokens.captureCredentialsForLogout(
      version: h.tokens.version,
      expectedUserId: expectedUserId,
    ),
    isNull,
  );
}

void _expectBoundCredentials(
  _Harness h, {
  required int userId,
  required String access,
  required String refresh,
  required int revision,
}) {
  final accepted = h.tokens.activeTokens;

  expect(accepted, isNotNull);
  expect(accepted!.validatedUserId, userId);
  expect(accepted.accessToken, access);
  expect(accepted.refreshToken, refresh);

  final captured = h.tokens.captureCredentialsForLogout(
    version: h.tokens.version,
    expectedUserId: userId,
  );

  expect(captured, isNotNull);
  expect(captured!.userId, userId);
  expect(captured.lifecycleVersion, h.tokens.version);
  expect(captured.revision, revision);
  expect(captured.accessToken, access);
  expect(captured.refreshToken, refresh);

  expect(h.storage.access, access);
  expect(h.storage.refresh, refresh);
}

void main() {
  group('AuthService remote logout outcomes', () {
    test(
      'passes the exact captured snapshot once and confirms HTTP 200',
      () async {
        final h = _Harness();
        final captured = await h.acceptFixture(_pairA);

        // Remote logout must remain usable after local invalidation.
        h.tokens.beginLifecycle();

        h.api.logoutReply = (_) =>
            _logoutResponse(200, {'message': 'Logout successful.'});

        final result = await _invokePureRemoteLogout(h, captured);

        _expectOutcome(result, RemoteLogoutOutcome.confirmed, 200);
        expect(h.api.logoutArguments.single, same(captured));
      },
    );

    final successfulBodies = <String, Object?>{
      'missing body': null,
      'empty body': <String, dynamic>{},
      'empty message': {'message': ''},
      'invalid message type': {'message': 123},
      'non-map body': ['unexpected display data'],
      'sensitive message': {'message': _refreshA},
      'unreadable body': _UnreadableBody(),
    };

    for (final entry in successfulBodies.entries) {
      test('HTTP 200 with ${entry.key} remains confirmed', () async {
        final h = _Harness();
        final captured = await h.acceptFixture(_pairA);

        h.api.logoutReply = (_) => _logoutResponse(200, entry.value);

        final result = await _invokePureRemoteLogout(h, captured);

        _expectOutcome(result, RemoteLogoutOutcome.confirmed, 200);
      });
    }

    for (final status in [400, 401, 403, 429]) {
      test(
        'mapped HTTP $status is rejected with its status preserved',
        () async {
          final h = _Harness();
          final captured = await h.acceptFixture(_pairA);

          h.api.logoutReply = (_) {
            throw ApiException(
              '$_backendDetail $_accessA $_refreshA',
              statusCode: status,
              fieldErrors: {
                'refresh': [_refreshA, _backendDetail],
              },
            );
          };

          final result = await _invokePureRemoteLogout(h, captured);

          _expectOutcome(result, RemoteLogoutOutcome.rejected, status);
        },
      );
    }

    for (final status in [408, 500, 502, 503, 504]) {
      test('mapped HTTP $status remains uncertain', () async {
        final h = _Harness();
        final captured = await h.acceptFixture(_pairA);

        h.api.logoutReply = (_) {
          throw ApiException('$_backendDetail $_refreshA', statusCode: status);
        };

        final result = await _invokePureRemoteLogout(h, captured);

        _expectOutcome(result, RemoteLogoutOutcome.uncertain, status);
      });
    }

    final returnedStatuses = <int?, RemoteLogoutOutcome>{
      null: RemoteLogoutOutcome.uncertain,
      204: RemoteLogoutOutcome.uncertain,
      302: RemoteLogoutOutcome.uncertain,
      400: RemoteLogoutOutcome.rejected,
      408: RemoteLogoutOutcome.uncertain,
      503: RemoteLogoutOutcome.uncertain,
    };

    for (final entry in returnedStatuses.entries) {
      test(
        'defensive returned status ${entry.key} is classified safely',
        () async {
          final h = _Harness();
          final captured = await h.acceptFixture(_pairA);

          // The real transport normally throws for non-200 responses.
          // This exercises AuthService's defensive response branch.
          h.api.logoutReply = (_) => _logoutResponse(entry.key, {
            'detail': '$_backendDetail $_refreshA',
          });

          final result = await _invokePureRemoteLogout(h, captured);

          _expectOutcome(result, entry.value, entry.key);
        },
      );
    }

    final statuslessFailures = <String, ApiException>{
      'connection failure': const ApiException(
        'Unable to connect. Please try again.',
      ),
      'timeout': const ApiException('The request timed out. Please try again.'),
      'local transport rejection': const ApiException(
        'The captured logout request has already been dispatched.',
      ),
    };

    for (final entry in statuslessFailures.entries) {
      test('${entry.key} is uncertain with null HTTP status', () async {
        final h = _Harness();
        final captured = await h.acceptFixture(_pairA);

        h.api.logoutReply = (_) => throw entry.value;

        final result = await _invokePureRemoteLogout(h, captured);

        _expectOutcome(result, RemoteLogoutOutcome.uncertain, null);
      });
    }

    test('ApiException carrying status 200 is not confirmation', () async {
      final h = _Harness();
      final captured = await h.acceptFixture(_pairA);

      h.api.logoutReply = (_) {
        throw const ApiException(
          'The operation was not confirmed.',
          statusCode: 200,
        );
      };

      final result = await _invokePureRemoteLogout(h, captured);

      _expectOutcome(result, RemoteLogoutOutcome.uncertain, 200);
    });

    final operationalFailures = <String, Exception>{
      'unexpected timeout': TimeoutException('$_backendDetail $_refreshA'),
      'format exception': FormatException(_backendDetail, _refreshA),
      'generic exception': Exception('$_backendDetail $_accessA'),
    };

    for (final entry in operationalFailures.entries) {
      test(
        '${entry.key} becomes a credential-free uncertain outcome',
        () async {
          final h = _Harness();
          final captured = await h.acceptFixture(_pairA);

          h.api.logoutReply = (_) => throw entry.value;

          final result = await _invokePureRemoteLogout(h, captured);

          _expectOutcome(result, RemoteLogoutOutcome.uncertain, null);
        },
      );
    }

    final programmingFailures = <String, Error>{
      'StateError': StateError('Fictional programmer defect.'),
      'ArgumentError': ArgumentError('Fictional programmer defect.'),
    };

    for (final entry in programmingFailures.entries) {
      test(
        '${entry.key} propagates instead of inventing a logout outcome',
        () async {
          final h = _Harness();
          final captured = await h.acceptFixture(_pairA);

          h.api.logoutReply = (_) => throw entry.value;

          await h.fails(
            () => _invokePureRemoteLogout(h, captured),
            same(entry.value),
          );
        },
      );
    }

    test(
      'backend text and field errors are neither returned nor logged',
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
        final captured = await h.acceptFixture(_pairA);

        h.api.logoutReply = (_) {
          throw ApiException(
            '$_backendDetail $_accessA $_refreshA',
            statusCode: 400,
            fieldErrors: {
              'refresh': [_refreshA, _requestDetail],
            },
          );
        };

        final result = await _invokePureRemoteLogout(h, captured);

        _expectOutcome(result, RemoteLogoutOutcome.rejected, 400);
        expect(messages, isEmpty);
      },
    );

    test('remote method integrates with the real captured transport', () async {
      final h = _Harness();
      final captured = await h.acceptFixture(_pairA);

      // No logoutReply override: use the real ApiClient method,
      // with the in-memory Dio adapter.
      final result = await _invokePureRemoteLogout(
        h,
        captured,
        additionalWireCalls: 1,
      );

      _expectOutcome(result, RemoteLogoutOutcome.confirmed, 200);
      expect(h.adapter.calls.single.path, ApiConfig.logoutEndpoint);
      expect(h.adapter.calls.single.method, 'POST');
    });

    test(
      'late Account A result cannot change a newly logged-in Account B',
      () async {
        final h = _Harness();
        final capturedA = await h.acceptFixture(_pairA);
        final remotePause = h.barrier();

        h.api.logoutReply = (_) async {
          await remotePause.pause();
          return _logoutResponse(200, {'message': 'Fixture success.'});
        };

        final oldRemote = h.succeeds(() async {
          final result = await h.auth.logoutRemotely(capturedA);
          _expectOutcome(result, RemoteLogoutOutcome.confirmed, 200);
        });

        await h.waitFor(remotePause, oldRemote);

        h.loginUser = _user(2, 'provider');
        h.identityUser = Map<String, dynamic>.from(h.loginUser);
        h.loginAccess = _accessB;
        h.loginRefresh = _refreshB;

        final userB = await h.login();
        expect(userB.id, 2);

        final stateB = _SessionObservation(h);

        remotePause.release();
        await oldRemote;

        stateB.expectUnchanged(h);

        expect(h.api.logoutArguments, hasLength(1));
        expect(h.api.logoutArguments.single, same(capturedA));

        _expectBoundCredentials(
          h,
          userId: 2,
          access: _accessB,
          refresh: _refreshB,
          revision: 2,
        );
      },
    );
  });

  group('AuthService validated identity binding', () {
    final accounts = <String, int>{'driver': 1, 'provider': 2};

    for (final account in accounts.entries) {
      for (final mode in [
        'login',
        'saved access',
        'expired access',
        'refresh only',
      ]) {
        test('${account.key} $mode binds only after validated me', () async {
          final h = _Harness(userId: account.value, role: account.key);

          if (mode == 'saved access') {
            h.storage.access = h.loginAccess;
            h.storage.refresh = h.loginRefresh;
          } else if (mode == 'expired access') {
            h.storage.access = _expiredAccess;
            h.storage.refresh = h.loginRefresh;
          } else if (mode == 'refresh only') {
            h.storage.refresh = h.loginRefresh;
          }

          final originalAccess = h.storage.access;
          final originalRefresh = h.storage.refresh;
          final identityPause = h.barrier();

          h.identityPause = identityPause;

          UserModel? validatedUser;

          final operation = h.succeeds(() async {
            if (mode == 'login') {
              validatedUser = await h.login();
            } else {
              final version = h.tokens.beginLifecycle();

              final restored = await h.auth.restoreSession(version: version);

              expect(restored.status, SessionStatus.authenticated);
              expect(restored.user, isNotNull);
              validatedUser = restored.user;
            }
          });

          await h.waitFor(identityPause, operation);

          _expectNotAccepted(h, account.value);

          expect(h.storage.access, originalAccess);
          expect(h.storage.refresh, originalRefresh);

          expect(
            h.storage.operations.where(
              (operation) =>
                  operation == 'write:access' || operation == 'write:refresh',
            ),
            isEmpty,
          );

          identityPause.release();
          await operation;

          expect(validatedUser!.id, account.value);
          expect(validatedUser!.role, account.key);
          expect(validatedUser!.isEmailVerified, isTrue);

          final usesRefresh =
              mode == 'expired access' || mode == 'refresh only';

          _expectBoundCredentials(
            h,
            userId: account.value,
            access: usesRefresh ? h.renewedAccess : h.loginAccess,
            refresh: h.loginRefresh,
            revision: 1,
          );

          expect(
            h.api.postPaths.where(
              (path) => path == ApiConfig.tokenRefreshEndpoint,
            ),
            hasLength(usesRefresh ? 1 : 0),
          );

          final expectedValidationTokens = mode == 'expired access'
              ? [_expiredAccess, h.renewedAccess]
              : [usesRefresh ? h.renewedAccess : h.loginAccess];

          expect(h.api.validatedAccessTokens, expectedValidationTokens);

          expect(h.api.logoutArguments, isEmpty);
          expect(h.runtimeRenewals, 0);
        });
      }

      test(
        '${account.key} same-user runtime refresh preserves identity',
        () async {
          final h = _Harness(userId: account.value, role: account.key);

          await h.login();

          final version = h.tokens.version;

          if (account.key == 'provider') {
            h.replacementRefresh = _rotatedRefresh;
          }

          h.identityUser = {
            ...h.identityUser,
            'username': 'fictional_updated_profile',
          };

          final refreshed = await h.auth
              .refreshAndValidateSession(
                version: version,
                refreshToken: h.loginRefresh,
                expectedUserId: account.value,
              )
              .timeout(_watchdog);

          expect(refreshed.id, account.value);
          expect(refreshed.role, account.key);
          expect(refreshed.username, 'fictional_updated_profile');
          expect(h.tokens.version, version);

          _expectBoundCredentials(
            h,
            userId: account.value,
            access: h.renewedAccess,
            refresh: h.replacementRefresh ?? h.loginRefresh,
            revision: 2,
          );

          expect(h.storage.clearCalls, 0);
          expect(h.api.logoutArguments, isEmpty);
          expect(h.runtimeRenewals, 0);
        },
      );
    }

    test(
      'Login me identity mismatch is rejected before credential writes',
      () async {
        final h = _Harness();

        // Login claims user 1, but /me/ identifies user 2.
        h.identityUser = _user(2, 'provider');

        await h.fails(() => h.login(), isA<ApiException>());

        _expectNotAccepted(h, 1);

        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);

        expect(
          h.storage.operations.where(
            (operation) =>
                operation == 'write:access' || operation == 'write:refresh',
          ),
          isEmpty,
        );
      },
    );

    test(
      'runtime identity mismatch rejects candidate before acceptance',
      () async {
        final h = _Harness();

        await h.login();

        final version = h.tokens.version;
        final accepted = h.tokens.activeTokens;
        final revision = h.tokens.activeCredentialSnapshot!.revision;
        final beforeStorage = List<String>.of(h.storage.operations);

        h.identityUser = _user(2, 'provider');

        await h.fails(
          () => h.auth.refreshAndValidateSession(
            version: version,
            refreshToken: h.loginRefresh,
            expectedUserId: 1,
          ),
          isA<SessionIdentityMismatchException>(),
        );

        expect(h.tokens.version, version);
        expect(h.tokens.activeTokens, same(accepted));
        expect(h.tokens.activeCredentialSnapshot!.revision, revision);
        expect(h.storage.operations, beforeStorage);
        expect(h.storage.clearCalls, 0);

        _expectBoundCredentials(
          h,
          userId: 1,
          access: _accessA,
          refresh: _refreshA,
          revision: 1,
        );
      },
    );

    test('unverified me identity cannot establish Login binding', () async {
      final h = _Harness();

      // The Login response remains verified. Only /me/ is unverified.
      h.identityUser = {...h.identityUser, 'is_email_verified': false};

      await h.fails(
        () => h.login(),
        isA<ApiException>().having(
          (error) => error.statusCode,
          'statusCode',
          401,
        ),
      );

      _expectNotAccepted(h, 1);

      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);
      expect(
        h.storage.operations.where(
          (operation) =>
              operation == 'write:access' || operation == 'write:refresh',
        ),
        isEmpty,
      );
    });

    test(
      'obsolete identity validation cannot overwrite a newer binding',
      () async {
        final h = _Harness();
        final identityPause = h.barrier();

        h.identityPause = identityPause;

        final oldLogin = h.fails(
          () => h.login(),
          isA<ObsoleteSessionOperation>(),
        );

        await h.waitFor(identityPause, oldLogin);

        _expectNotAccepted(h, 1);

        // The pending request already holds its local barrier reference.
        h.identityPause = null;

        await h.acceptFixture(_pairB);
        final versionB = h.tokens.version;
        final stateB = _SessionObservation(h);

        identityPause.release();
        await oldLogin;

        stateB.expectUnchanged(h);
        expect(h.tokens.version, versionB);

        _expectBoundCredentials(
          h,
          userId: 2,
          access: _accessB,
          refresh: _refreshB,
          revision: 1,
        );
      },
    );
  });

  group('AuthService existing cleanup interaction', () {
    test(
      'remote rejection does not discard pending password-reset cleanup',
      () async {
        final h = _Harness();
        final capturedA = await h.acceptFixture(_pairA);

        h.storage.failClear = true;

        final reset = await h.auth
            .confirmPasswordReset(
              uid: 'fixture-reset-uid',
              token: 'fixture-reset-token',
              newPassword: 'fixture-new-password',
              newPasswordConfirm: 'fixture-new-password',
            )
            .timeout(_watchdog);

        expect(reset.localTokensCleared, isFalse);
        expect(h.storage.clearCalls, 1);

        h.api.logoutReply = (_) {
          throw const ApiException(
            'Simulated remote rejection.',
            statusCode: 401,
          );
        };

        final remote = await _invokePureRemoteLogout(h, capturedA);

        _expectOutcome(remote, RemoteLogoutOutcome.rejected, 401);
        expect(h.storage.clearCalls, 1);

        h.storage.failClear = false;

        expect(
          await h.auth.retryPasswordResetTokenCleanup().timeout(_watchdog),
          isTrue,
        );

        expect(h.storage.clearCalls, 2);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);

        expect(
          h.adapter.calls.where(
            (call) => call.path == ApiConfig.passwordResetConfirmEndpoint,
          ),
          hasLength(1),
        );
      },
    );
  });
}
