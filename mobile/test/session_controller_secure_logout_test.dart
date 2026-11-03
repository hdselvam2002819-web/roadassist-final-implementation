import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Fictional, deliberately non-JWT values.
const _accessA = 'fixture-logout-account-a-access';
const _refreshA = 'fixture-logout-account-a-refresh';
const _candidateAccess = 'fixture-logout-candidate-access';
const _accessB = 'fixture-logout-account-b-access';
const _refreshB = 'fixture-logout-account-b-refresh';
const _backendText = 'fixture-private-backend-diagnostic';
const _password = 'fixture-password-input';

const _watchdog = Duration(seconds: 5);

const _sensitiveValues = <String>[
  _accessA,
  _refreshA,
  _candidateAccess,
  _accessB,
  _refreshB,
  _backendText,
  _password,
];

Map<String, dynamic> _user(int id, String role) {
  return {
    'id': id,
    'username': 'fictional_user_$id',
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
      Headers.contentTypeHeader: ['application/json'],
    },
  );
}

Matcher get _obsolete => isA<ObsoleteSessionOperation>();

Matcher get _internalFailure => isA<StateError>().having(
  (error) => error.message,
  'sanitized message',
  'An internal sign-out error occurred. '
      'Device cleanup was still attempted.',
);

void _expectNoSecrets(Object? value) {
  final text = value.toString();

  for (final secret in _sensitiveValues) {
    expect(text, isNot(contains(secret)));
  }
}

class _Gate {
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

  int clearCalls = 0;

  bool leaveRefresh = false;
  bool failSuppressionWrites = false;
  bool failAccessDeletion = false;
  bool failRefreshDeletion = false;
  bool failAccessVerification = false;
  bool failRefreshVerification = false;
  bool throwAfterDeletion = false;

  _Gate? pauseClear;
  _Gate? pauseAccessWrite;

  final events = <String>[];
  final accessWrites = <String>[];
  final refreshWrites = <String>[];

  @override
  Future<String?> readAccessToken() async {
    events.add('read:access');

    if (clearCalls > 0 && failAccessVerification) {
      throw StateError(_backendText);
    }

    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read:refresh');

    if (clearCalls > 0 && failRefreshVerification) {
      throw StateError(_backendText);
    }

    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    events.add('read:marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    events.add('marker:start:$suppressed');

    if (suppressed && failSuppressionWrites) {
      throw StateError(_backendText);
    }

    marker = suppressed;
    events.add('marker:done:$suppressed');
  }

  @override
  Future<void> saveAccessToken(String token) async {
    accessWrites.add(token);
    events.add('access:start:$token');

    final pause = pauseAccessWrite;
    pauseAccessWrite = null;

    if (pause != null) {
      await pause.pause();
    }

    access = token;
    events.add('access:done:$token');
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refreshWrites.add(token);
    refresh = token;
    events.add('refresh:done:$token');
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    events.add('clear:start');

    final pause = pauseClear;
    pauseClear = null;

    if (pause != null) {
      await pause.pause();
    }

    var deletionFailed = false;

    events.add('delete:access');

    if (failAccessDeletion) {
      deletionFailed = true;
    } else {
      access = null;
    }

    // Model the independent second deletion attempt.
    events.add('delete:refresh');

    if (failRefreshDeletion) {
      deletionFailed = true;
    } else if (!leaveRefresh) {
      refresh = null;
    }

    events.add('clear:done');

    if (deletionFailed || throwAfterDeletion) {
      throw StateError(_backendText);
    }
  }
}

// Production coordinator behaviour is retained except for narrowly scoped
// capture-failure injection and observation.
class _CaptureCoordinator extends SessionTokenCoordinator {
  _CaptureCoordinator(super.storage);

  int captureCalls = 0;
  Object? captureFailure;
  bool returnNoCapture = false;

  Future<bool>? lastCleanupFuture;
  int? lastCleanupVersion;

  @override
  LogoutCredentialSnapshot? captureCredentialsForLogout({
    required int version,
    required int expectedUserId,
  }) {
    captureCalls++;

    final failure = captureFailure;

    if (failure != null) {
      throw failure;
    }

    if (returnNoCapture) {
      return null;
    }

    return super.captureCredentialsForLogout(
      version: version,
      expectedUserId: expectedUserId,
    );
  }

  @override
  Future<bool> clearCredentials(int version) {
    lastCleanupVersion = version;
    lastCleanupFuture = null;

    final original = super.clearCredentials(version);
    lastCleanupFuture = original;

    // Return the exact production Future. Do not introduce an async
    // wrapper or substitute a separately completed Future.
    return original;
  }
}

// Inherited request/interceptor code accesses this effective coordinator.
// Dispose the unused base-constructor coordinator as well.
class _InstrumentedApiClient extends ApiClient {
  _InstrumentedApiClient(super.tokenStorage, Dio dio)
    : coordinator = _CaptureCoordinator(tokenStorage),
      super(dio: dio);

  final _CaptureCoordinator coordinator;

  @override
  SessionTokenCoordinator get sessionTokens => coordinator;

  void disposeCoordinators() {
    coordinator.dispose();
    super.sessionTokens.dispose();
  }
}

class _ObservedAuthService extends AuthService {
  _ObservedAuthService(super.api, super.storage);

  final remoteCalls = <LogoutCredentialSnapshot>[];

  int restorationCalls = 0;

  // Test-only programming-failure injection at the service boundary.
  Object? remoteFailure;

  @override
  Future<RemoteLogoutResult> logoutRemotely(
    LogoutCredentialSnapshot credentials,
  ) {
    remoteCalls.add(credentials);

    final failure = remoteFailure;

    if (failure != null) {
      throw failure;
    }

    return super.logoutRemotely(credentials);
  }

  @override
  Future<SessionRestorationResult> restoreSession({required int version}) {
    restorationCalls++;
    return super.restoreSession(version: version);
  }
}

class _Call {
  _Call(RequestOptions options, this.body)
    : method = options.method.toUpperCase(),
      path = options.uri.path,
      headers = Map<String, dynamic>.from(options.headers);

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Object? body;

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
    final bytes = <int>[];

    if (requestStream != null) {
      await for (final chunk in requestStream) {
        bytes.addAll(chunk);
      }
    }

    final Object? body = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));

    final call = _Call(options, body);
    calls.add(call);

    return await respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({String role = 'driver', _MemoryStorage? storage})
    : storage = storage ?? _MemoryStorage(),
      accountA = _user(1, role),
      accountB = _user(2, 'provider') {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
      ),
    );

    adapter.respond = _reply;
    dio.httpClientAdapter = adapter;

    api = _InstrumentedApiClient(this.storage, dio);
    auth = _ObservedAuthService(api, this.storage);
    session = SessionController(auth);

    expect(identical(api.sessionTokens, tokens), isTrue);
    expect(identical(auth.sessionTokens, tokens), isTrue);
    expect(identical(tokens.storage, this.storage), isTrue);

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbacks++;

      return session.renewAuthenticatedSession(version: version);
    });

    addTearDown(() async {
      for (final gate in _gates) {
        gate.release();
      }

      try {
        // Drain original operations as well as watchdog assertions.
        await Future.wait<void>(_drains).timeout(_watchdog);
        await Future.wait<void>(_checks).timeout(_watchdog);
      } finally {
        disposeController();
        dio.close(force: true);
        api.disposeCoordinators();
      }
    });
  }

  final _MemoryStorage storage;
  final Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;
  final adapter = _RecordingAdapter();

  late final Dio dio;
  late final _InstrumentedApiClient api;
  late final _ObservedAuthService auth;
  late final SessionController session;

  int logoutStatus = 200;
  int refreshStatus = 200;
  int accountBLoginStatus = 200;

  DioExceptionType? logoutTransportFailure;

  _Gate? pauseLogout;
  _Gate? pauseRefresh;
  _Gate? pauseAccountBIdentity;

  int runtimeCallbacks = 0;
  bool _controllerDisposed = false;

  final _gates = <_Gate>[];
  final _checks = <Future<void>>[];
  final _drains = <Future<void>>[];

  _CaptureCoordinator get tokens => api.coordinator;

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  _Gate gate() {
    final value = _Gate();
    _gates.add(value);
    return value;
  }

  Future<void> succeeds(Future<dynamic> operation) {
    return _check(operation);
  }

  Future<void> fails(Future<dynamic> operation, Matcher error) {
    return _check(operation, error: error);
  }

  Future<void> _check(Future<dynamic> operation, {Matcher? error}) {
    final drain = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    _drains.add(drain);

    final checked = expectLater(
      operation.timeout(_watchdog),
      error == null ? completes : throwsA(error),
    );

    _checks.add(checked);

    // Preserve the original assertion for explicit awaiting and teardown.
    // This observer prevents an early unhandled assertion error while
    // another checkpoint is being awaited.
    unawaited(checked.then<void>((_) {}, onError: (Object _, StackTrace _) {}));

    return checked;
  }

  Future<void> waitFor(_Gate gate, Future<void> operation) {
    return Future.any<void>([
      gate.reached,
      operation.then<void>((_) {
        throw StateError(
          'The operation completed before its expected checkpoint.',
        );
      }),
    ]).timeout(_watchdog);
  }

  Future<void> loginA() async {
    final accepted = await session
        .login(email: accountA['email'] as String, password: _password)
        .timeout(_watchdog);

    expect(accepted, isTrue);
    expect(session.isAuthenticated, isTrue);
    expect(session.currentUser?.id, 1);
    expect(tokens.activeTokens?.validatedUserId, 1);
  }

  Future<void> loginB() async {
    final accepted = await session
        .login(email: accountB['email'] as String, password: _password)
        .timeout(_watchdog);

    expect(accepted, isTrue);
    expect(session.isAuthenticated, isTrue);
    expect(session.currentUser?.id, 2);
    expect(tokens.activeTokens?.validatedUserId, 2);
  }

  Future<void> waitForVerifiedLocalCleanup() async {
    final original = tokens.lastCleanupFuture;
    final version = tokens.version;

    if (original == null) {
      throw StateError('Logout has not started credential cleanup.');
    }

    expect(tokens.lastCleanupVersion, version);

    // The controller has already awaited this exact Future inside
    // _performLogoutCleanup before logout() returned to the test.
    //
    // This helper registers later. The controller therefore consumes
    // successful completion and records its local outcome before this
    // helper resumes. No extra storage operation or sleep is needed.
    final cleared = await original.timeout(_watchdog);

    expect(cleared, isTrue);
    expect(identical(tokens.lastCleanupFuture, original), isTrue);
    expect(tokens.lastCleanupVersion, version);
    expect(tokens.version, version);

    expect(storage.clearCalls, greaterThan(0));
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(storage.marker, isTrue);
    expect(session.isAuthenticated, isFalse);
    expect(tokens.activeTokens, isNull);
  }

  void disposeController() {
    if (_controllerDisposed) {
      return;
    }

    _controllerDisposed = true;
    session.dispose();
  }

  Future<ResponseBody> _reply(RequestOptions options, _Call call) async {
    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      final body = call.body as Map;
      final isB = body['email'] == accountB['email'];

      if (isB && accountBLoginStatus != 200) {
        return _json(accountBLoginStatus, {
          'detail': 'Fictional sign-in rejected.',
        });
      }

      return _json(200, {
        'access': isB ? _accessB : _accessA,
        'refresh': isB ? _refreshB : _refreshA,
        'user': isB ? accountB : accountA,
      });
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      final isB = call.authorization == 'Bearer $_accessB';
      final isA =
          call.authorization == 'Bearer $_accessA' ||
          call.authorization == 'Bearer $_candidateAccess';

      if (!isB && !isA) {
        return _json(401, {'detail': 'Fictional credential rejected.'});
      }

      final profile = Map<String, dynamic>.from(isB ? accountB : accountA);

      final pause = isB ? pauseAccountBIdentity : null;

      if (pause != null) {
        await pause.pause();
      }

      return _json(200, profile);
    }

    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      final status = refreshStatus;
      final pause = pauseRefresh;

      if (pause != null) {
        await pause.pause();
      }

      if (status != 200) {
        return _json(status, {'detail': 'Fictional refresh rejection.'});
      }

      // Match the current backend: no refresh-token rotation.
      return _json(200, {'access': _candidateAccess});
    }

    if (call.method == 'POST' && call.path == ApiConfig.logoutEndpoint) {
      final status = logoutStatus;
      final failure = logoutTransportFailure;
      final pause = pauseLogout;

      if (pause != null) {
        await pause.pause();
      }

      if (failure != null) {
        throw DioException(
          requestOptions: options,
          type: failure,
          error: StateError(_backendText),
        );
      }

      return _json(status, {
        'detail': '$_backendText $_accessA $_refreshA',
        'refresh': [_refreshA],
      });
    }

    throw StateError('Unexpected fixture endpoint.');
  }
}

class _StateSnapshot {
  _StateSnapshot(_Harness h)
    : user = h.session.currentUser,
      authenticated = h.session.isAuthenticated,
      status = h.session.status,
      loading = h.session.isLoading,
      loggingOut = h.session.isLoggingOut,
      canRetry = h.session.canRetryLogoutCleanup,
      error = h.session.errorMessage,
      version = h.tokens.version,
      accepted = h.tokens.activeTokens,
      revision = h.tokens.activeCredentialSnapshot?.revision,
      access = h.storage.access,
      refresh = h.storage.refresh,
      marker = h.storage.marker,
      clearCalls = h.storage.clearCalls,
      result = h.session.logoutResult,
      captureCalls = h.tokens.captureCalls,
      cleanupFuture = h.tokens.lastCleanupFuture,
      networkCalls = h.adapter.calls.length,
      remoteCalls = h.auth.remoteCalls.length,
      storageEvents = List<String>.of(h.storage.events),
      accessWrites = List<String>.of(h.storage.accessWrites),
      refreshWrites = List<String>.of(h.storage.refreshWrites);

  final Object? user;
  final bool authenticated;
  final SessionStatus status;
  final bool loading;
  final bool loggingOut;
  final bool canRetry;
  final String? error;
  final int version;
  final SessionTokenPair? accepted;
  final int? revision;
  final String? access;
  final String? refresh;
  final bool marker;
  final int clearCalls;
  final SessionLogoutResult? result;
  final int captureCalls;
  final Future<bool>? cleanupFuture;
  final int networkCalls;
  final int remoteCalls;
  final List<String> storageEvents;
  final List<String> accessWrites;
  final List<String> refreshWrites;

  void expectUnchanged(_Harness h) {
    expect(h.session.currentUser, same(user));
    expect(h.session.isAuthenticated, authenticated);
    expect(h.session.status, status);
    expect(h.session.isLoading, loading);
    expect(h.session.isLoggingOut, loggingOut);
    expect(h.session.canRetryLogoutCleanup, canRetry);
    expect(h.session.errorMessage, error);
    expect(h.tokens.version, version);
    expect(h.tokens.activeTokens, same(accepted));
    expect(h.tokens.activeCredentialSnapshot?.revision, revision);
    expect(h.storage.access, access);
    expect(h.storage.refresh, refresh);
    expect(h.storage.marker, marker);
    expect(h.storage.clearCalls, clearCalls);
    expect(h.session.logoutResult, same(result));
    expect(h.tokens.captureCalls, captureCalls);
    expect(h.tokens.lastCleanupFuture, same(cleanupFuture));
    expect(h.adapter.calls.length, networkCalls);
    expect(h.auth.remoteCalls.length, remoteCalls);
    expect(h.storage.events, storageEvents);
    expect(h.storage.accessWrites, accessWrites);
    expect(h.storage.refreshWrites, refreshWrites);
  }
}

void _expectNotAuthenticated(_Harness h) {
  expect(h.session.currentUser, isNull);
  expect(h.session.isAuthenticated, isFalse);
  expect(h.tokens.activeTokens, isNull);
  expect(h.tokens.activeCredentialSnapshot, isNull);
}

void _expectCleared(_Harness h) {
  _expectNotAuthenticated(h);

  expect(h.session.status, SessionStatus.signedOut);
  expect(h.session.isLoading, isFalse);
  expect(h.session.isLoggingOut, isFalse);
  expect(h.session.canRetryLogoutCleanup, isFalse);
  expect(h.storage.access, isNull);
  expect(h.storage.refresh, isNull);
  expect(h.storage.marker, isTrue);

  final result = h.session.logoutResult;

  expect(result, isNotNull);
  expect(result!.localOutcome, LocalLogoutOutcome.cleared);
  expect(result.localCleanupVerified, isTrue);
}

void _expectStorageRecovery(_Harness h) {
  _expectNotAuthenticated(h);

  expect(h.session.status, SessionStatus.storageFailure);
  expect(h.session.isLoading, isFalse);
  expect(h.session.isLoggingOut, isFalse);
  expect(h.session.canRetryLogoutCleanup, isTrue);

  final result = h.session.logoutResult;

  expect(result, isNotNull);
  expect(result!.localOutcome, LocalLogoutOutcome.storageFailure);
  expect(result.localCleanupVerified, isFalse);
  expect(h.session.errorMessage, isNotNull);
}

void _expectCapturedAccountA(
  _Harness h, {
  required int version,
  required int revision,
}) {
  final captured = h.auth.remoteCalls.single;

  expect(captured.userId, 1);
  expect(captured.lifecycleVersion, version);
  expect(captured.revision, revision);
  expect(captured.accessToken, _accessA);
  expect(captured.refreshToken, _refreshA);
}

void _expectLogoutWireCredentials(_Harness h) {
  final call = h.callsAt(ApiConfig.logoutEndpoint).single;

  expect(call.method, 'POST');
  expect(call.authorization, 'Bearer $_accessA');
  expect(call.body, {'refresh': _refreshA});
}

void _expectPrivateResult(_Harness h) {
  final result = h.session.logoutResult;

  expect(result, isNotNull);

  _expectNoSecrets(result);
  _expectNoSecrets(result!.localOutcome);
  _expectNoSecrets(result.remoteAttempted);
  _expectNoSecrets(result.remoteResult);
  _expectNoSecrets(result.remoteResult?.outcome);
  _expectNoSecrets(result.remoteResult?.statusCode);
  _expectNoSecrets(h.session.errorMessage);
}

void main() {
  group('SessionController secure logout: fixture wiring', () {
    test('all layers use the same effective coordinator', () async {
      final h = _Harness();

      expect(identical(h.api.sessionTokens, h.tokens), isTrue);
      expect(identical(h.auth.sessionTokens, h.tokens), isTrue);
      expect(identical(h.tokens.storage, h.storage), isTrue);

      await h.loginA();

      expect(h.tokens.version, greaterThan(0));
      expect(h.tokens.activeTokens!.validatedUserId, 1);

      // Exercise an ordinary protected request, not staged validation.
      // This proves inherited ApiClient dispatch reads the effective
      // coordinator rather than its unused base-constructor instance.
      final response = await h.api.get(ApiConfig.meEndpoint).timeout(_watchdog);

      expect(response.statusCode, 200);
      expect(
        h.callsAt(ApiConfig.meEndpoint).last.authorization,
        'Bearer $_accessA',
      );
      expect(h.runtimeCallbacks, 0);

      // The controller must also observe this coordinator's lifecycle.
      h.tokens.beginLifecycle();

      expect(h.session.currentUser, isNull);
      expect(h.session.isAuthenticated, isFalse);
      expect(h.session.status, SessionStatus.signedOut);
    });
  });

  group('SessionController secure logout: basic operation', () {
    for (final role in ['driver', 'provider']) {
      test(
        '$role logout captures its validated identity immediately',
        () async {
          final h = _Harness(role: role);
          await h.loginA();

          final version = h.tokens.version;
          final revision = h.tokens.activeCredentialSnapshot!.revision;
          final callsBefore = h.adapter.calls.length;

          final deletion = h.gate();
          final remote = h.gate();

          h.storage.pauseClear = deletion;
          h.pauseLogout = remote;

          final operation = h.session.logout();

          // These checks deliberately precede the first test await.
          _expectNotAuthenticated(h);
          expect(h.session.status, SessionStatus.checking);
          expect(h.session.isLoading, isTrue);
          expect(h.session.isLoggingOut, isTrue);
          expect(h.tokens.version, version + 1);

          final checked = h.succeeds(operation);

          await h.waitFor(deletion, checked);
          await h.waitFor(remote, checked);

          expect(h.session.currentUser, isNull);
          expect(h.storage.marker, isTrue);
          expect(h.storage.access, _accessA);
          expect(h.storage.refresh, _refreshA);

          _expectCapturedAccountA(h, version: version, revision: revision);

          _expectLogoutWireCredentials(h);

          expect(h.tokens.captureCalls, 1);

          deletion.release();
          remote.release();
          await checked;

          _expectCleared(h);

          final result = h.session.logoutResult!;

          expect(result.remoteAttempted, isTrue);
          expect(result.remoteRevocationConfirmed, isTrue);
          expect(result.remoteResult!.outcome, RemoteLogoutOutcome.confirmed);
          expect(result.remoteResult!.statusCode, 200);
          expect(h.tokens.version, version + 1);
          expect(h.storage.clearCalls, 1);

          expect(h.adapter.calls.length, callsBefore + 1);
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
          expect(h.runtimeCallbacks, 0);
          expect(h.auth.restorationCalls, 0);

          final deletionIndex = h.storage.events.lastIndexOf('clear:done');

          expect(
            h.storage.events.skip(deletionIndex + 1),
            containsAllInOrder(['read:access', 'read:refresh']),
          );

          _expectPrivateResult(h);
        },
      );
    }

    final httpOutcomes = <int, RemoteLogoutOutcome>{
      400: RemoteLogoutOutcome.rejected,
      401: RemoteLogoutOutcome.rejected,
      403: RemoteLogoutOutcome.rejected,
      429: RemoteLogoutOutcome.rejected,
      408: RemoteLogoutOutcome.uncertain,
      500: RemoteLogoutOutcome.uncertain,
      503: RemoteLogoutOutcome.uncertain,
    };

    for (final entry in httpOutcomes.entries) {
      test('HTTP ${entry.key} cannot prevent verified local cleanup', () async {
        final h = _Harness();
        await h.loginA();

        final callsBefore = h.adapter.calls.length;
        h.logoutStatus = entry.key;

        await h.succeeds(h.session.logout());

        _expectCleared(h);

        final result = h.session.logoutResult!;

        expect(result.remoteAttempted, isTrue);
        expect(result.remoteRevocationConfirmed, isFalse);
        expect(result.remoteResult!.outcome, entry.value);
        expect(result.remoteResult!.statusCode, entry.key);

        expect(h.storage.clearCalls, 1);
        expect(h.auth.remoteCalls, hasLength(1));
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        expect(h.adapter.calls.length, callsBefore + 1);
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        expect(h.runtimeCallbacks, 0);

        _expectPrivateResult(h);
      });
    }

    for (final failure in [
      DioExceptionType.connectionError,
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
    ]) {
      test('${failure.name} cannot prevent verified local cleanup', () async {
        final h = _Harness();
        await h.loginA();

        h.logoutTransportFailure = failure;

        await h.succeeds(h.session.logout());

        _expectCleared(h);

        final result = h.session.logoutResult!;

        expect(result.remoteAttempted, isTrue);
        expect(result.remoteRevocationConfirmed, isFalse);
        expect(result.remoteResult!.outcome, RemoteLogoutOutcome.uncertain);
        expect(result.remoteResult!.statusCode, isNull);

        expect(h.storage.clearCalls, 1);
        expect(h.auth.remoteCalls, hasLength(1));
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        expect(h.runtimeCallbacks, 0);
      });
    }

    test(
      'concurrent and repeated calls share the exact logout future',
      () async {
        final h = _Harness();
        await h.loginA();

        final remote = h.gate();
        h.pauseLogout = remote;

        final first = h.session.logout();
        final second = h.session.logout();

        expect(identical(first, second), isTrue);

        final firstCheck = h.succeeds(first);
        final secondCheck = h.succeeds(second);

        await h.waitFor(remote, firstCheck);

        final third = h.session.logout();
        expect(identical(first, third), isTrue);
        final thirdCheck = h.succeeds(third);

        expect(h.auth.remoteCalls, hasLength(1));
        expect(h.tokens.captureCalls, 1);
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));

        remote.release();

        await Future.wait<void>([firstCheck, secondCheck, thirdCheck]);

        _expectCleared(h);
        expect(h.storage.clearCalls, 1);

        await h.fails(h.session.logout(), _obsolete);

        expect(h.auth.remoteCalls, hasLength(1));
        expect(h.storage.clearCalls, 1);
      },
    );
  });

  group('SessionController secure logout: cleanup failures', () {
    test('verified leftover credentials produce suppressed recovery', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.leaveRefresh = true;

      await h.succeeds(h.session.logout());

      _expectNotAuthenticated(h);
      expect(h.session.status, SessionStatus.suppressed);
      expect(h.session.isLoading, isFalse);
      expect(h.session.canRetryLogoutCleanup, isTrue);

      expect(h.storage.access, isNull);
      expect(h.storage.refresh, _refreshA);
      expect(h.storage.marker, isTrue);

      final result = h.session.logoutResult!;

      expect(result.localOutcome, LocalLogoutOutcome.credentialsRemain);
      expect(result.localCleanupVerified, isFalse);
      expect(result.remoteRevocationConfirmed, isTrue);

      expect(h.session.status, isNot(SessionStatus.signedOut));
    });

    final failures = <String, void Function(_MemoryStorage)>{
      'suppression write failure': (storage) {
        storage.failSuppressionWrites = true;
      },
      'access deletion failure': (storage) {
        storage.failAccessDeletion = true;
      },
      'refresh deletion failure': (storage) {
        storage.failRefreshDeletion = true;
      },
      'access verification failure': (storage) {
        storage.failAccessVerification = true;
      },
      'refresh verification failure': (storage) {
        storage.failRefreshVerification = true;
      },
      'error reported after both deletions': (storage) {
        storage.throwAfterDeletion = true;
      },
    };

    for (final entry in failures.entries) {
      test('${entry.key} is not successful local logout', () async {
        final h = _Harness();
        await h.loginA();

        entry.value(h.storage);

        await h.succeeds(h.session.logout());

        _expectStorageRecovery(h);

        expect(h.storage.clearCalls, 1);
        expect(h.session.logoutResult!.remoteRevocationConfirmed, isTrue);
        expect(h.session.status, isNot(SessionStatus.signedOut));

        _expectPrivateResult(h);
      });
    }

    test('both deletion attempts occur even when the first fails', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.failAccessDeletion = true;
      h.storage.failRefreshDeletion = true;

      await h.succeeds(h.session.logout());

      _expectStorageRecovery(h);

      expect(h.storage.access, _accessA);
      expect(h.storage.refresh, _refreshA);
      expect(
        h.storage.events,
        containsAllInOrder([
          'delete:access',
          'delete:refresh',
          'clear:done',
          'read:access',
          'read:refresh',
        ]),
      );
    });

    test(
      'failed suppression plus retained tokens never claims safety',
      () async {
        final h = _Harness();
        await h.loginA();

        h.storage.failSuppressionWrites = true;
        h.storage.failAccessDeletion = true;
        h.storage.failRefreshDeletion = true;

        await h.succeeds(h.session.logout());

        _expectStorageRecovery(h);

        expect(h.storage.marker, isFalse);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);
        expect(
          h.session.errorMessage,
          contains('protection after an app restart could not be verified'),
        );

        final before = _StateSnapshot(h);

        h.session.showLogin();

        before.expectUnchanged(h);
      },
    );

    test('cleanup retry is local-only and retains remote evidence', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.leaveRefresh = true;
      await h.succeeds(h.session.logout());

      final previous = h.session.logoutResult!;
      final previousRemote = previous.remoteResult;
      final version = h.tokens.version;
      final networkCalls = h.adapter.calls.length;
      final captures = h.tokens.captureCalls;

      h.storage.leaveRefresh = false;

      await h.succeeds(h.session.retryLogoutCleanup());

      _expectCleared(h);

      expect(h.tokens.version, version);
      expect(h.storage.clearCalls, 2);
      expect(h.tokens.captureCalls, captures);
      expect(h.adapter.calls.length, networkCalls);
      expect(h.auth.remoteCalls, hasLength(1));
      expect(h.session.logoutResult!.remoteResult, same(previousRemote));
      expect(h.session.logoutResult!.remoteAttempted, isTrue);
    });

    test('concurrent cleanup retries share one local operation', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.leaveRefresh = true;
      await h.succeeds(h.session.logout());

      final deletion = h.gate();
      h.storage
        ..leaveRefresh = false
        ..pauseClear = deletion;

      final first = h.session.retryLogoutCleanup();
      final second = h.session.retryLogoutCleanup();
      final joinedLogout = h.session.logout();

      expect(identical(first, second), isTrue);
      expect(identical(first, joinedLogout), isTrue);

      final firstCheck = h.succeeds(first);
      final secondCheck = h.succeeds(second);
      final logoutCheck = h.succeeds(joinedLogout);

      await h.waitFor(deletion, firstCheck);

      expect(h.storage.clearCalls, 2);
      expect(h.auth.remoteCalls, hasLength(1));
      expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
      expect(h.session.isLoggingOut, isTrue);

      deletion.release();

      await Future.wait<void>([firstCheck, secondCheck, logoutCheck]);

      _expectCleared(h);
      expect(h.storage.clearCalls, 2);
    });

    test(
      'failed cleanup retry remains recovery and never resends logout',
      () async {
        final h = _Harness();
        await h.loginA();

        h.storage.leaveRefresh = true;
        await h.succeeds(h.session.logout());

        final version = h.tokens.version;

        await h.succeeds(h.session.retryLogoutCleanup());

        _expectNotAuthenticated(h);
        expect(h.session.status, SessionStatus.suppressed);
        expect(h.session.canRetryLogoutCleanup, isTrue);
        expect(h.session.logoutResult!.localCleanupVerified, isFalse);

        expect(h.tokens.version, version);
        expect(h.storage.clearCalls, 2);
        expect(h.auth.remoteCalls, hasLength(1));
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
      },
    );

    test('restoreSession recovery routes to cleanup-only retry', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.throwAfterDeletion = true;
      await h.succeeds(h.session.logout());

      _expectStorageRecovery(h);

      final version = h.tokens.version;
      final networkCalls = h.adapter.calls.length;

      h.storage.throwAfterDeletion = false;

      await h.succeeds(h.session.restoreSession());

      _expectCleared(h);

      expect(h.tokens.version, version);
      expect(h.storage.clearCalls, 2);
      expect(h.auth.restorationCalls, 0);
      expect(h.adapter.calls.length, networkCalls);
      expect(h.auth.remoteCalls, hasLength(1));
    });
  });

  group('SessionController secure logout: navigation protection', () {
    test('showLogin cannot bypass pending local cleanup', () async {
      final h = _Harness();
      await h.loginA();

      final deletion = h.gate();
      h.storage.pauseClear = deletion;

      final checked = h.succeeds(h.session.logout());

      await h.waitFor(deletion, checked);

      final before = _StateSnapshot(h);
      var notifications = 0;
      h.session.addListener(() => notifications++);

      h.session.showLogin();

      before.expectUnchanged(h);
      expect(notifications, 0);
      expect(h.session.status, SessionStatus.checking);

      final accepted = await h.session
          .login(email: h.accountB['email'] as String, password: _password)
          .timeout(_watchdog);

      expect(accepted, isFalse);
      before.expectUnchanged(h);
      expect(notifications, 0);

      deletion.release();
      await checked;

      _expectCleared(h);
    });

    for (final storageFailure in [false, true]) {
      test(
        'showLogin cannot bypass '
        '${storageFailure ? 'unverified' : 'verified leftover'} cleanup',
        () async {
          final h = _Harness();
          await h.loginA();

          if (storageFailure) {
            h.storage.throwAfterDeletion = true;
          } else {
            h.storage.leaveRefresh = true;
          }

          await h.succeeds(h.session.logout());

          final before = _StateSnapshot(h);
          var notifications = 0;
          h.session.addListener(() => notifications++);

          h.session.showLogin();

          before.expectUnchanged(h);
          expect(notifications, 0);
          expect(h.session.canRetryLogoutCleanup, isTrue);
          expect(h.session.isAuthenticated, isFalse);
        },
      );
    }

    for (final storageFailure in [false, true]) {
      test(
        'direct login cannot bypass '
        '${storageFailure ? 'storageFailure' : 'suppressed'} cleanup',
        () async {
          final h = _Harness();
          await h.loginA();

          if (storageFailure) {
            // Both slots become absent, but a reported operation error
            // means cleanup is still unverified.
            h.storage.throwAfterDeletion = true;
          } else {
            h.storage.leaveRefresh = true;
          }

          await h.succeeds(h.session.logout());

          expect(
            h.session.status,
            storageFailure
                ? SessionStatus.storageFailure
                : SessionStatus.suppressed,
          );
          expect(h.session.isLoading, isFalse);
          expect(h.session.errorMessage, isNotNull);
          expect(h.session.canRetryLogoutCleanup, isTrue);

          final before = _StateSnapshot(h);
          final loginRequests = h.callsAt(ApiConfig.loginEndpoint).length;

          var notifications = 0;
          h.session.addListener(() => notifications++);

          // Do not call showLogin first. Exercise the direct public API.
          final accepted = await h.session
              .login(email: h.accountB['email'] as String, password: _password)
              .timeout(_watchdog);

          expect(accepted, isFalse);
          before.expectUnchanged(h);
          expect(notifications, 0);
          expect(h.callsAt(ApiConfig.loginEndpoint).length, loginRequests);
          expect(h.session.logoutResult!.localCleanupVerified, isFalse);

          // Recovery must remain usable after the rejected Login.
          h.storage
            ..leaveRefresh = false
            ..throwAfterDeletion = false;

          await h.succeeds(h.session.retryLogoutCleanup());

          _expectCleared(h);
          expect(h.tokens.version, before.version);
          expect(h.storage.clearCalls, 2);
          expect(h.auth.remoteCalls, hasLength(1));

          // The guard must allow direct Login after verified recovery.
          await h.loginB();

          expect(h.tokens.version, before.version + 1);
          expect(h.storage.access, _accessB);
          expect(h.storage.refresh, _refreshB);
          expect(h.storage.marker, isFalse);
          expect(h.callsAt(ApiConfig.loginEndpoint).length, loginRequests + 1);
        },
      );
    }

    test('direct login is allowed after verified local cleanup', () async {
      final h = _Harness();
      await h.loginA();

      await h.succeeds(h.session.logout());
      _expectCleared(h);

      final version = h.tokens.version;
      final loginRequests = h.callsAt(ApiConfig.loginEndpoint).length;

      // No navigation helper is required after successful cleanup.
      await h.loginB();

      expect(h.tokens.version, version + 1);
      expect(h.session.currentUser!.id, 2);
      expect(h.tokens.activeTokens!.validatedUserId, 2);
      expect(h.storage.access, _accessB);
      expect(h.storage.refresh, _refreshB);
      expect(h.storage.marker, isFalse);
      expect(h.session.logoutResult, isNull);
      expect(h.storage.clearCalls, 1);
      expect(h.auth.remoteCalls, hasLength(1));
      expect(h.callsAt(ApiConfig.loginEndpoint).length, loginRequests + 1);
    });

    test('verified cleanup permits intentional fresh Login', () async {
      final h = _Harness();
      await h.loginA();

      await h.succeeds(h.session.logout());
      _expectCleared(h);

      final version = h.tokens.version;

      h.session.showLogin();

      expect(h.tokens.version, version + 1);
      expect(h.session.status, SessionStatus.signedOut);
      expect(h.session.logoutResult, isNull);
      expect(h.tokens.activeTokens, isNull);
      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);

      await h.loginB();

      expect(h.tokens.activeTokens!.accessToken, _accessB);
      expect(h.tokens.activeTokens!.refreshToken, _refreshB);
      expect(h.tokens.activeTokens!.validatedUserId, 2);
      expect(h.storage.marker, isFalse);

      final before = _StateSnapshot(h);

      await h.fails(h.session.retryLogoutCleanup(), _obsolete);

      before.expectUnchanged(h);
    });

    test(
      'restart after verified cleanup cannot restore the old account',
      () async {
        final h = _Harness();
        await h.loginA();

        await h.succeeds(h.session.logout());

        final restarted = _Harness(storage: h.storage);

        await restarted.succeeds(restarted.session.restoreSession());

        expect(restarted.session.status, SessionStatus.signedOut);
        expect(restarted.session.isAuthenticated, isFalse);
        expect(restarted.session.currentUser, isNull);
        expect(restarted.tokens.activeTokens, isNull);
        expect(restarted.adapter.calls, isEmpty);
        expect(restarted.auth.remoteCalls, isEmpty);
      },
    );

    test(
      'restart with suppressed leftovers never sends identity validation',
      () async {
        final h = _Harness();
        await h.loginA();

        h.storage.leaveRefresh = true;
        await h.succeeds(h.session.logout());

        final restarted = _Harness(storage: h.storage);

        await restarted.succeeds(restarted.session.restoreSession());

        expect(restarted.session.status, SessionStatus.suppressed);
        expect(restarted.session.isAuthenticated, isFalse);
        expect(restarted.session.currentUser, isNull);
        expect(restarted.adapter.calls, isEmpty);
        expect(restarted.tokens.activeTokens, isNull);
      },
    );
  });

  group('SessionController secure logout: lifecycle races', () {
    test(
      'paused replacement captures the old accepted pair, not the candidate',
      () async {
        final h = _Harness();
        await h.loginA();

        final version = h.tokens.version;
        final revision = h.tokens.activeCredentialSnapshot!.revision;

        final writingCandidate = h.gate();
        h.storage.pauseAccessWrite = writingCandidate;

        final renewalCheck = h.fails(
          h.session.renewAuthenticatedSession(version: version),
          _obsolete,
        );

        await h.waitFor(writingCandidate, renewalCheck);

        expect(h.session.isAuthenticated, isTrue);
        expect(h.tokens.activeTokens, isNull);
        expect(h.storage.access, _accessA);

        final remote = h.gate();
        h.pauseLogout = remote;

        final logoutCheck = h.succeeds(h.session.logout());

        await h.waitFor(remote, logoutCheck);

        _expectCapturedAccountA(h, version: version, revision: revision);

        _expectLogoutWireCredentials(h);
        _expectNotAuthenticated(h);

        expect(h.storage.clearCalls, 0);

        writingCandidate.release();
        await renewalCheck;

        remote.release();
        await logoutCheck;

        _expectCleared(h);

        expect(h.storage.clearCalls, 1);
        expect(h.storage.accessWrites, contains(_candidateAccess));
        expect(h.auth.remoteCalls.single.accessToken, isNot(_candidateAccess));
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(1));

        // A native write may finish after invalidation. It must never
        // become accepted, and queued cleanup must remove it.
        expect(
          h.storage.events.indexOf('access:done:$_candidateAccess'),
          lessThan(h.storage.events.lastIndexOf('clear:done')),
        );
      },
    );

    for (final refreshStatus in [200, 401]) {
      test(
        'late refresh HTTP $refreshStatus cannot revive or clean up a logged-out session',
        () async {
          final h = _Harness();
          await h.loginA();

          final version = h.tokens.version;
          final refresh = h.gate();

          h.pauseRefresh = refresh;
          h.refreshStatus = refreshStatus;

          final renewalCheck = h.fails(
            h.session.renewAuthenticatedSession(version: version),
            _obsolete,
          );

          await h.waitFor(refresh, renewalCheck);

          await h.succeeds(h.session.logout());

          _expectCleared(h);

          final before = _StateSnapshot(h);

          refresh.release();
          await renewalCheck;

          before.expectUnchanged(h);

          expect(h.storage.clearCalls, 1);
          expect(h.storage.accessWrites, isNot(contains(_candidateAccess)));
          expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        },
      );
    }

    test(
      'late Account A result cannot alter authenticated Account B',
      () async {
        final h = _Harness();
        await h.loginA();

        final remote = h.gate();
        h.pauseLogout = remote;

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        await h.waitFor(remote, oldLogout);
        await h.waitForVerifiedLocalCleanup();

        h.session.showLogin();
        await h.loginB();

        final before = _StateSnapshot(h);

        remote.release();
        await oldLogout;

        before.expectUnchanged(h);

        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser!.id, 2);
        expect(h.tokens.activeTokens!.validatedUserId, 2);
        expect(h.auth.remoteCalls.single.userId, 1);

        _expectLogoutWireCredentials(h);
      },
    );

    test(
      'late Account A result cannot finish a pending Account B Login',
      () async {
        final h = _Harness();
        await h.loginA();

        final remote = h.gate();
        h.pauseLogout = remote;

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        await h.waitFor(remote, oldLogout);
        await h.waitForVerifiedLocalCleanup();

        h.session.showLogin();

        final identity = h.gate();
        h.pauseAccountBIdentity = identity;

        final newLogin = h.succeeds(h.loginB());

        await h.waitFor(identity, newLogin);

        expect(h.session.isLoading, isTrue);
        expect(h.session.isAuthenticated, isFalse);

        final before = _StateSnapshot(h);

        remote.release();
        await oldLogout;

        before.expectUnchanged(h);
        expect(h.session.isLoading, isTrue);

        identity.release();
        await newLogin;

        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser!.id, 2);
      },
    );

    test(
      'late Account A result cannot overwrite newer Login error text',
      () async {
        final h = _Harness();
        await h.loginA();

        final remote = h.gate();
        h.pauseLogout = remote;

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        await h.waitFor(remote, oldLogout);
        await h.waitForVerifiedLocalCleanup();

        h.session.showLogin();
        h.accountBLoginStatus = 400;

        final accepted = await h.session
            .login(email: h.accountB['email'] as String, password: _password)
            .timeout(_watchdog);

        expect(accepted, isFalse);
        expect(h.session.errorMessage, isNotNull);
        expect(h.session.isLoading, isFalse);

        final before = _StateSnapshot(h);

        remote.release();
        await oldLogout;

        before.expectUnchanged(h);
      },
    );

    test(
      'old deletion completes before a newer lifecycle saves Account B',
      () async {
        final h = _Harness();
        await h.loginA();

        final deletion = h.gate();
        h.storage.pauseClear = deletion;

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        await h.waitFor(deletion, oldLogout);

        final blocked = _StateSnapshot(h);
        h.session.showLogin();
        blocked.expectUnchanged(h);

        // Model an independent trusted lifecycle transition.
        // This is not normal Login navigation bypassing its guard.
        h.tokens.beginLifecycle();
        h.session.showLogin();

        final newLogin = h.succeeds(h.loginB());

        expect(h.session.isLoading, isTrue);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);

        deletion.release();

        await Future.wait<void>([oldLogout, newLogin]);

        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser!.id, 2);
        expect(h.storage.access, _accessB);
        expect(h.storage.refresh, _refreshB);
        expect(h.storage.marker, isFalse);
        expect(h.storage.clearCalls, 1);

        expect(
          h.storage.events.lastIndexOf('clear:done'),
          lessThan(h.storage.events.indexOf('access:done:$_accessB')),
        );
      },
    );

    test(
      'reentrant lifecycle change cannot be adopted by old logout',
      () async {
        final h = _Harness();
        await h.loginA();

        final originalVersion = h.tokens.version;
        var armed = true;
        Future<void>? newLogin;

        void reenter() {
          if (!armed) {
            return;
          }

          armed = false;

          h.tokens.beginLifecycle();
          h.session.showLogin();
          newLogin = h.succeeds(h.loginB());
        }

        h.tokens.addListener(reenter);

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        expect(newLogin, isNotNull);

        await newLogin!;
        final before = _StateSnapshot(h);

        await oldLogout;

        before.expectUnchanged(h);

        expect(h.tokens.version, greaterThan(originalVersion + 1));
        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser!.id, 2);
        expect(h.storage.clearCalls, 0);
        expect(h.auth.remoteCalls.single.lifecycleVersion, originalVersion);
        expect(h.auth.remoteCalls.single.userId, 1);

        h.tokens.removeListener(reenter);
      },
    );

    test(
      'disposal prevents notifications but does not cancel local cleanup',
      () async {
        final h = _Harness();
        await h.loginA();

        final deletion = h.gate();
        final remote = h.gate();

        h.storage.pauseClear = deletion;
        h.pauseLogout = remote;

        var notifications = 0;
        h.session.addListener(() => notifications++);

        final oldLogout = h.fails(h.session.logout(), _obsolete);

        await h.waitFor(deletion, oldLogout);
        await h.waitFor(remote, oldLogout);

        final beforeDispose = notifications;

        h.disposeController();

        deletion.release();
        remote.release();

        await oldLogout;

        expect(notifications, beforeDispose);
        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);
        expect(h.tokens.activeTokens, isNull);
        expect(h.auth.remoteCalls, hasLength(1));
      },
    );
  });

  group('SessionController secure logout: unexpected failures and privacy', () {
    test('remote programming Error cannot interrupt local cleanup', () async {
      final h = _Harness();
      await h.loginA();

      final deletion = h.gate();
      h.storage.pauseClear = deletion;

      h.auth.remoteFailure = StateError('$_backendText $_accessA $_refreshA');

      final checked = h.fails(h.session.logout(), _internalFailure);

      await h.waitFor(deletion, checked);

      _expectNotAuthenticated(h);

      expect(h.session.status, SessionStatus.checking);
      expect(h.session.isLoading, isTrue);
      expect(h.storage.clearCalls, 1);

      deletion.release();
      await checked;

      _expectCleared(h);

      final result = h.session.logoutResult!;

      expect(result.remoteAttempted, isTrue);
      expect(result.remoteResult, isNull);
      expect(result.remoteRevocationConfirmed, isFalse);
      expect(h.auth.remoteCalls, hasLength(1));

      _expectPrivateResult(h);
    });

    test(
      'capture programming Error still removes authentication and cleans up',
      () async {
        final h = _Harness();
        await h.loginA();

        h.tokens.captureFailure = StateError(
          '$_backendText $_accessA $_refreshA',
        );

        final operation = h.session.logout();

        _expectNotAuthenticated(h);
        expect(h.session.status, SessionStatus.checking);

        await h.fails(operation, _internalFailure);

        _expectCleared(h);

        final result = h.session.logoutResult!;

        expect(result.remoteAttempted, isFalse);
        expect(result.remoteResult, isNull);
        expect(result.remoteRevocationConfirmed, isFalse);
        expect(h.auth.remoteCalls, isEmpty);
        expect(h.callsAt(ApiConfig.logoutEndpoint), isEmpty);
        expect(h.storage.clearCalls, 1);

        _expectPrivateResult(h);
      },
    );

    test(
      'missing capture performs local cleanup without invented revocation',
      () async {
        final h = _Harness();
        await h.loginA();

        h.tokens.returnNoCapture = true;

        await h.succeeds(h.session.logout());

        _expectCleared(h);

        final result = h.session.logoutResult!;

        expect(result.remoteAttempted, isFalse);
        expect(result.remoteResult, isNull);
        expect(result.remoteRevocationConfirmed, isFalse);
        expect(h.auth.remoteCalls, isEmpty);
        expect(h.callsAt(ApiConfig.logoutEndpoint), isEmpty);
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        expect(h.storage.clearCalls, 1);
      },
    );

    test(
      'capture operational exception does not prevent local cleanup',
      () async {
        final h = _Harness();
        await h.loginA();

        h.tokens.captureFailure = FormatException(_backendText);

        await h.succeeds(h.session.logout());

        _expectCleared(h);
        expect(h.session.logoutResult!.remoteAttempted, isFalse);
        expect(h.session.logoutResult!.remoteRevocationConfirmed, isFalse);
        expect(h.auth.remoteCalls, isEmpty);
        expect(h.storage.clearCalls, 1);

        _expectPrivateResult(h);
      },
    );

    test(
      'backend private text and credentials never enter results or diagnostics',
      () async {
        final h = _Harness();
        await h.loginA();

        final logs = <String>[];
        final originalDebugPrint = debugPrint;

        debugPrint = (String? message, {int? wrapWidth}) {
          logs.add(message ?? '');
        };

        addTearDown(() {
          debugPrint = originalDebugPrint;
        });

        h.logoutStatus = 400;

        await h.succeeds(h.session.logout());

        _expectCleared(h);
        _expectPrivateResult(h);
        _expectNoSecrets(logs.join('\n'));

        expect(h.session.logoutResult!.remoteResult!.statusCode, 400);
        expect(
          h.session.logoutResult!.remoteResult!.outcome,
          RemoteLogoutOutcome.rejected,
        );
      },
    );
  });
}
