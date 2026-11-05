import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Fictional labels only; none are real credentials.
const _accessA = 'scope-fixture-access-a';
const _refreshA = 'scope-fixture-refresh-a';
const _renewedA = 'scope-fixture-renewed-a';
const _accessB = 'scope-fixture-access-b';
const _refreshB = 'scope-fixture-refresh-b';
const _oldImage = '/media/profile_images/scope_old.png';
const _newImage = '/media/profile_images/scope_new.png';
const _private = 'fictional-private-scope-marker';
const _limit = Duration(seconds: 5);

Map<String, dynamic> _account({
  int id = 101,
  String role = 'driver',
  bool verified = true,
}) {
  return {
    'id': id,
    'username': 'fictional_scope_user_$id',
    'email': 'scope$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': verified,
    'profile_image': _oldImage,
  };
}

Uint8List _imageBytes() {
  // These tests exercise controller/service ownership, not image decoding.
  return Uint8List.fromList(utf8.encode('fictional-scope-image-content'));
}

Matcher _apiFailure(int? status) {
  return throwsA(
    isA<ApiException>().having(
      (error) => error.statusCode,
      'HTTP status',
      status,
    ),
  );
}

Matcher get _obsolete => throwsA(isA<ObsoleteSessionOperation>());

class _Gate {
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future.timeout(_limit);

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

  bool leaveRefresh = false;
  bool failReadsAfterClear = false;
  bool failNextAccessWrite = false;

  _Gate? pauseClear;
  _Gate? pauseAccessWrite;

  int clearCalls = 0;
  final events = <String>[];

  void _checkRead() {
    if (failReadsAfterClear && clearCalls > 0) {
      throw StateError(_private);
    }
  }

  @override
  Future<String?> readAccessToken() async {
    events.add('read-access');
    _checkRead();
    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read-refresh');
    _checkRead();
    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    events.add('read-marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    events.add('write-marker:$suppressed');
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    events.add('write-access:start');

    final gate = pauseAccessWrite;
    pauseAccessWrite = null;
    if (gate != null) {
      await gate.pause();
    }

    if (failNextAccessWrite) {
      failNextAccessWrite = false;
      throw StateError(_private);
    }

    access = token;
    events.add('write-access:done');
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    events.add('write-refresh');
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    events.add('clear:start');

    final gate = pauseClear;
    pauseClear = null;
    if (gate != null) {
      await gate.pause();
    }

    events.add('delete-access');
    access = null;

    events.add('delete-refresh');
    if (!leaveRefresh) {
      refresh = null;
    }

    events.add('clear:done');
  }
}

/// Instrumentation only: retain and return the exact production Future.
class _ObservedTokens extends SessionTokenCoordinator {
  _ObservedTokens(super.storage);

  Future<bool>? lastCleanupFuture;
  int? lastCleanupVersion;

  @override
  Future<bool> clearCredentials(int version) {
    lastCleanupVersion = version;
    final original = super.clearCredentials(version);
    lastCleanupFuture = original;
    return original;
  }
}

/// Mirrors the established secure-logout fixture.
///
/// Every inherited interceptor/request path uses the effective coordinator
/// exposed by this getter. The unused base coordinator is also disposed.
class _ObservedApi extends ApiClient {
  _ObservedApi(super.storage, {required Dio dio})
    : coordinator = _ObservedTokens(storage),
      super(dio: dio);

  final _ObservedTokens coordinator;

  @override
  SessionTokenCoordinator get sessionTokens => coordinator;

  void disposeCoordinators() {
    coordinator.dispose();
    super.sessionTokens.dispose();
  }
}

class _Reply {
  const _Reply({this.status = 200, this.body, this.failure, this.gate});

  final int status;
  final Object? body;
  final DioExceptionType? failure;
  final _Gate? gate;
}

class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      path = options.uri.path;

  final String method;
  final String path;

  String get summary => '$method $path';
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final Future<ResponseBody> Function(RequestOptions) respond;
  final calls = <_Call>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add(_Call(options));

    // Drain any serialized multipart request entirely in memory.
    if (requestStream != null) {
      await for (final _ in requestStream) {
        // No filesystem or network access.
      }
    }

    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({
    String role = 'driver',
    String roleB = 'provider',
    bool injectProfile = true,
    _MemoryStorage? storage,
  }) : storage = storage ?? _MemoryStorage(),
       accountA = _account(role: role),
       accountB = _account(id: 202, role: roleB) {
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

    adapter = _Adapter(_respond);
    dio.httpClientAdapter = adapter;

    api = _ObservedApi(this.storage, dio: dio);
    auth = AuthService(api, this.storage);
    profile = ProfileService(api);

    session = injectProfile
        ? SessionController(auth, profileService: profile)
        : SessionController(auth);

    session.addListener(() => notifications++);

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbacks++;
      return session.renewAuthenticatedSession(version: version);
    });

    addTearDown(close);
  }

  final _MemoryStorage storage;
  final Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;

  late final Dio dio;
  late final _Adapter adapter;
  late final _ObservedApi api;
  late final AuthService auth;
  late final ProfileService profile;
  late final SessionController session;

  _Reply? loginReply;
  _Reply? savedIdentityReply;
  _Reply? refreshReply;
  _Reply? renewedIdentityReply;
  _Reply? imageReply;
  _Reply? logoutReply;
  _Reply? resetReply;

  int notifications = 0;
  int runtimeCallbacks = 0;

  bool _controllerDisposed = false;
  bool _closed = false;

  final _gates = <_Gate>[];
  final _settled = <Future<void>>[];
  final unexpectedRequests = <String>[];

  _ObservedTokens get tokens => api.coordinator;

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);
    return result;
  }

  Future<T> track<T>(Future<T> work) {
    final guarded = work.timeout(_limit);
    _settled.add(
      guarded.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    return guarded;
  }

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  Future<bool> signIn({bool asB = false}) {
    final account = asB ? accountB : accountA;
    return track(
      session.login(
        email: account['email'] as String,
        password: 'fictional-login-input',
      ),
    );
  }

  Future<void> login({bool asB = false}) async {
    expect(await signIn(asB: asB), isTrue);
    expect(session.isAuthenticated, isTrue);
    expect(session.currentUser?.id, asB ? 202 : 101);
  }

  void seedSavedSession() {
    storage
      ..access = _accessA
      ..refresh = _refreshA
      ..marker = false;
  }

  Future<void> restore() => track(session.restoreSession());

  Future<void> renew() {
    return track(session.renewAuthenticatedSession(version: tokens.version));
  }

  Future<void> logout() => track(session.logout());

  Future<bool> upload({Uint8List? bytes}) {
    return track(
      session.uploadProfileImage(
        bytes: bytes ?? _imageBytes(),
        fileName: 'fictional_scope.png',
      ),
    );
  }

  Future<bool> remove() => track(session.removeProfileImage());

  Future<void> waitForVerifiedLocalCleanup() async {
    final original = tokens.lastCleanupFuture;
    final version = tokens.version;

    if (original == null) {
      throw StateError('Logout has not started cleanup.');
    }

    // The controller registered its await on this exact Future before
    // logout() returned. This later await resumes after that consumer.
    expect(await original.timeout(_limit), isTrue);
    expect(identical(tokens.lastCleanupFuture, original), isTrue);
    expect(tokens.lastCleanupVersion, version);
    expect(tokens.version, version);
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(storage.marker, isTrue);
  }

  String? _authorization(RequestOptions options) {
    for (final entry in options.headers.entries) {
      if (entry.key.toLowerCase() == 'authorization') {
        return entry.value?.toString();
      }
    }
    return null;
  }

  Future<ResponseBody> _apply(RequestOptions options, _Reply reply) async {
    // Freeze a late response before the barrier. Subsequent fixture
    // changes must not turn an old account response into a new one.
    final encoded = jsonEncode(reply.body);

    if (reply.gate != null) {
      await reply.gate!.pause();
    }

    final failure = reply.failure;
    if (failure != null) {
      throw DioException(
        requestOptions: options,
        type: failure,
        message: _private,
      );
    }

    return ResponseBody.fromString(
      encoded,
      reply.status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  Future<ResponseBody> _respond(RequestOptions options) async {
    final method = options.method.toUpperCase();
    final path = options.uri.path;

    if (method == 'POST' && path == ApiConfig.loginEndpoint) {
      final data = options.data as Map;
      final asB = data['email'] == accountB['email'];

      return _apply(
        options,
        loginReply ??
            _Reply(
              body: {
                'access': asB ? _accessB : _accessA,
                'refresh': asB ? _refreshB : _refreshA,
                'user': asB ? accountB : accountA,
              },
            ),
      );
    }

    if (method == 'POST' && path == ApiConfig.tokenRefreshEndpoint) {
      return _apply(
        options,
        refreshReply ?? const _Reply(body: {'access': _renewedA}),
      );
    }

    if (method == 'GET' && path == ApiConfig.meEndpoint) {
      switch (_authorization(options)) {
        case 'Bearer $_accessA':
          return _apply(options, savedIdentityReply ?? _Reply(body: accountA));
        case 'Bearer $_renewedA':
          return _apply(
            options,
            renewedIdentityReply ?? _Reply(body: accountA),
          );
        case 'Bearer $_accessB':
          return _apply(options, _Reply(body: accountB));
      }
    }

    if ((method == 'PATCH' || method == 'DELETE') &&
        path == ApiConfig.profileImageEndpoint) {
      final authorization = _authorization(options);
      final Map<String, dynamic> account;

      if (authorization == 'Bearer $_accessB') {
        account = accountB;
      } else if (authorization == 'Bearer $_accessA' ||
          authorization == 'Bearer $_renewedA') {
        account = accountA;
      } else {
        unexpectedRequests.add('$method $path: unexpected identity');
        throw StateError(_private);
      }

      return _apply(
        options,
        imageReply ??
            _Reply(
              body: {
                'user': {
                  ...account,
                  'profile_image': method == 'DELETE' ? null : _newImage,
                },
              },
            ),
      );
    }

    if (method == 'POST' && path == ApiConfig.logoutEndpoint) {
      return _apply(
        options,
        logoutReply ??
            const _Reply(body: {'message': 'Fictional logout confirmed.'}),
      );
    }

    if (method == 'POST' && path == ApiConfig.passwordResetConfirmEndpoint) {
      return _apply(
        options,
        resetReply ??
            const _Reply(body: {'message': 'Fictional reset confirmed.'}),
      );
    }

    unexpectedRequests.add('$method $path');
    throw StateError('Unexpected isolated-test request.');
  }

  void disposeController() {
    if (!_controllerDisposed) {
      _controllerDisposed = true;
      session.dispose();
    }
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    for (final gate in _gates) {
      gate.release();
    }

    try {
      // Completion listeners may start additional tracked work.
      var drained = 0;
      while (drained < _settled.length) {
        final batch = _settled.sublist(drained);
        drained = _settled.length;
        await Future.wait<void>(batch).timeout(_limit);
      }

      expect(unexpectedRequests, isEmpty);
    } finally {
      disposeController();
      api.disposeCoordinators();
      dio.close(force: true);
    }
  }
}

ProfileAccountScope _scope(_Harness h) {
  final result = h.session.captureProfileAccountScope();
  expect(result, isNotNull);
  expect(h.session.isProfileAccountScopeCurrent(result), isTrue);
  return result!;
}

void _expectNoScope(_Harness h, [ProfileAccountScope? previous]) {
  expect(h.session.captureProfileAccountScope(), isNull);
  expect(h.session.isProfileAccountScopeCurrent(null), isFalse);

  if (previous != null) {
    expect(h.session.isProfileAccountScopeCurrent(previous), isFalse);
  }
}

/// Snapshot only public controller/coordinator state and fictional storage.
Map<String, Object?> _snapshot(_Harness h) {
  return {
    'version': h.tokens.version,
    'revision': h.tokens.activeCredentialSnapshot?.revision,
    'acceptedPair': h.tokens.activeTokens,
    'access': h.storage.access,
    'refresh': h.storage.refresh,
    'marker': h.storage.marker,
    'clearCalls': h.storage.clearCalls,
    'storageEvents': List<String>.from(h.storage.events),
    'requests': h.adapter.calls.map((call) => call.summary).toList(),
    'runtimeCallbacks': h.runtimeCallbacks,
    'notifications': h.notifications,
    'user': h.session.currentUser,
    'status': h.session.status,
    'loading': h.session.isLoading,
    'error': h.session.errorMessage,
    'profileBusy': h.session.isUpdatingProfileImage,
    'profileError': h.session.profileImageError,
    'logoutResult': h.session.logoutResult,
    'scope': h.session.captureProfileAccountScope(),
  };
}

void main() {
  group('Fixture wiring and scope issuance', () {
    test('all layers use the same effective coordinator and storage', () {
      final h = _Harness();

      expect(identical(h.auth.sessionTokens, h.api.sessionTokens), isTrue);
      expect(identical(h.api.sessionTokens, h.tokens), isTrue);
      expect(identical(h.tokens.storage, h.storage), isTrue);
      _expectNoScope(h);
      expect(h.adapter.calls, isEmpty);
      expect(h.storage.events, isEmpty);
    });

    test('signed-out queries are pure and cannot issue a scope', () {
      final h = _Harness();
      final before = _snapshot(h);

      for (var index = 0; index < 10; index++) {
        _expectNoScope(h);
      }

      expect(_snapshot(h), equals(before));
    });

    for (final stage in ['login', 'identity']) {
      test('no scope during pending $stage validation', () async {
        final h = _Harness();
        final gate = h.gate();

        if (stage == 'login') {
          h.loginReply = _Reply(
            body: {
              'access': _accessA,
              'refresh': _refreshA,
              'user': h.accountA,
            },
            gate: gate,
          );
        } else {
          h.savedIdentityReply = _Reply(body: h.accountA, gate: gate);
        }

        final login = h.signIn();

        _expectNoScope(h);
        await gate.reached;
        expect(h.session.isLoading, isTrue);

        final before = _snapshot(h);
        _expectNoScope(h);
        expect(_snapshot(h), equals(before));

        gate.release();

        expect(await login, isTrue);
        _scope(h);
        expect(h.notifications, 2);
        expect(h.callsAt(ApiConfig.loginEndpoint), hasLength(1));
        expect(h.callsAt(ApiConfig.meEndpoint), hasLength(1));
      });
    }

    for (final role in ['driver', 'provider']) {
      for (final injectProfile in [false, true]) {
        test(
          '$role Login issues scope with ProfileService=$injectProfile',
          () async {
            final h = _Harness(role: role, injectProfile: injectProfile);
            await h.login();

            final scope = _scope(h);

            expect(
              identical(h.session.captureProfileAccountScope(), scope),
              isTrue,
            );
            expect(h.session.canMutateProfileImage, injectProfile);
            expect(h.notifications, 2);
          },
        );
      }

      test(
        '$role saved-access restoration issues scope after validation',
        () async {
          final h = _Harness(role: role);
          h.seedSavedSession();
          final gate = h.gate();
          h.savedIdentityReply = _Reply(body: h.accountA, gate: gate);

          final restoration = h.restore();

          _expectNoScope(h);
          await gate.reached;
          _expectNoScope(h);

          gate.release();
          await restoration;

          _scope(h);
          expect(h.session.currentUser?.role, role);
          expect(h.notifications, 2);
          expect(h.callsAt(ApiConfig.meEndpoint), hasLength(1));
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        },
      );
    }

    test('refresh-based restoration issues a validated scope', () async {
      final h = _Harness();
      h.seedSavedSession();
      h.savedIdentityReply = const _Reply(status: 401);

      await h.restore();

      _scope(h);
      expect(h.session.isAuthenticated, isTrue);
      expect(h.callsAt(ApiConfig.meEndpoint), hasLength(2));
      expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(1));
    });

    for (final stage in ['login', 'identity', 'unverified']) {
      test('failed $stage Login issues no scope', () async {
        final h = _Harness();

        switch (stage) {
          case 'login':
            h.loginReply = const _Reply(status: 401);
            break;
          case 'identity':
            h.savedIdentityReply = const _Reply(status: 401);
            break;
          case 'unverified':
            h.accountA['is_email_verified'] = false;
            break;
        }

        expect(await h.signIn(), isFalse);
        expect(h.session.isAuthenticated, isFalse);
        _expectNoScope(h);
      });
    }

    for (final scenario in [
      ('missing', SessionStatus.signedOut),
      ('rejected', SessionStatus.signedOut),
      ('unverified', SessionStatus.signedOut),
      ('temporary', SessionStatus.temporaryFailure),
    ]) {
      test('${scenario.$1} restoration issues no scope', () async {
        final h = _Harness();

        if (scenario.$1 != 'missing') {
          h.seedSavedSession();
        }

        switch (scenario.$1) {
          case 'rejected':
            h.savedIdentityReply = const _Reply(status: 401);
            h.refreshReply = const _Reply(status: 401);
            break;
          case 'unverified':
            h.accountA['is_email_verified'] = false;
            break;
          case 'temporary':
            h.savedIdentityReply = const _Reply(status: 503);
            break;
        }

        await h.restore();

        expect(h.session.status, scenario.$2);
        expect(h.session.isAuthenticated, isFalse);
        _expectNoScope(h);
      });
    }

    for (final role in ['admin', 'unexpected', 'Driver', '']) {
      test('accepted non-Profile role "$role" cannot obtain a scope', () async {
        final h = _Harness(role: role);
        await h.login();

        expect(h.session.isAuthenticated, isTrue);
        _expectNoScope(h);
      });
    }
  });

  group('Pure queries and controller ownership', () {
    test('repeated capture/check changes no observable state', () async {
      final h = _Harness();
      await h.login();
      final scope = _scope(h);
      final before = _snapshot(h);

      for (var index = 0; index < 20; index++) {
        expect(
          identical(h.session.captureProfileAccountScope(), scope),
          isTrue,
        );
        expect(h.session.isProfileAccountScopeCurrent(scope), isTrue);
        expect(h.session.isProfileAccountScopeCurrent(null), isFalse);
      }

      expect(_snapshot(h), equals(before));
    });

    test(
      'matching account/version values cannot cross controller ownership',
      () async {
        final first = _Harness();
        final second = _Harness();
        await first.login();
        await second.login();

        final scopeA = _scope(first);
        final scopeB = _scope(second);

        expect(first.tokens.version, second.tokens.version);
        expect(first.session.currentUser?.id, second.session.currentUser?.id);
        expect(identical(scopeA, scopeB), isFalse);

        final beforeA = _snapshot(first);
        final beforeB = _snapshot(second);

        expect(first.session.isProfileAccountScopeCurrent(scopeB), isFalse);
        expect(second.session.isProfileAccountScopeCurrent(scopeA), isFalse);

        expect(_snapshot(first), equals(beforeA));
        expect(_snapshot(second), equals(beforeB));
      },
    );

    test('scope diagnostics expose no captured ownership values', () async {
      final h = _Harness();
      await h.login();
      final scope = _scope(h);

      expect(scope.toString(), 'ProfileAccountScope');
      expect(scope.toString(), isNot(contains(_accessA)));
      expect(scope.toString(), isNot(contains(_refreshA)));
      expect(
        scope.toString(),
        isNot(contains(h.session.currentUser!.username)),
      );
      expect(scope.toString(), isNot(contains(h.session.currentUser!.email)));
    });

    test('rejected public operations do not revoke a valid scope', () async {
      final h = _Harness();
      await h.login();
      final scope = _scope(h);
      final before = _snapshot(h);

      await expectLater(
        h.track(
          h.session.renewAuthenticatedSession(version: h.tokens.version + 1),
        ),
        _obsolete,
      );
      await expectLater(h.track(h.session.retryLogoutCleanup()), _obsolete);

      expect(identical(_scope(h), scope), isTrue);
      expect(_snapshot(h), equals(before));
    });
  });

  group('Authentication boundaries', () {
    for (final asB in [false, true]) {
      test(
        '${asB ? 'Driver B Login' : 'same-account re-login'} replaces scope',
        () async {
          final h = _Harness(roleB: 'driver');
          await h.login();
          final old = _scope(h);
          final version = h.tokens.version;

          await h.login(asB: asB);

          final current = _scope(h);
          expect(identical(current, old), isFalse);
          expect(h.tokens.version, greaterThan(version));
          expect(h.session.isProfileAccountScopeCurrent(old), isFalse);

          final before = _snapshot(h);
          expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
          expect(_snapshot(h), equals(before));
        },
      );
    }

    test('same-account Logout and Login cannot revive the old scope', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);

      await h.logout();
      _expectNoScope(h, old);
      expect(h.session.logoutResult?.localCleanupVerified, isTrue);

      await h.login();

      expect(identical(_scope(h), old), isFalse);
      expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
    });

    test('failed re-login never revives the previous accepted scope', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);

      h.loginReply = const _Reply(status: 401);
      final failed = h.signIn();

      _expectNoScope(h, old);
      expect(await failed, isFalse);
      _expectNoScope(h, old);

      h.loginReply = null;
      await h.login();
      expect(identical(_scope(h), old), isFalse);
    });

    test(
      'restoration replacing an accepted session issues a fresh scope',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);

        final restoration = h.restore();
        _expectNoScope(h, old);
        await restoration;

        expect(identical(_scope(h), old), isFalse);
        expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
      },
    );

    test(
      'restart restoration cannot reuse a previous controller scope',
      () async {
        final storage = _MemoryStorage();
        final first = _Harness(storage: storage);
        await first.login();
        final old = _scope(first);
        final originalVersion = first.tokens.version;

        first.disposeController();
        _expectNoScope(first, old);

        final restarted = _Harness(storage: storage);
        await restarted.restore();

        final current = _scope(restarted);
        expect(restarted.tokens.version, originalVersion);
        expect(identical(current, old), isFalse);
        expect(restarted.session.isProfileAccountScopeCurrent(old), isFalse);
      },
    );

    test(
      'showLogin performs a real revocation without issuing scope',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final version = h.tokens.version;

        h.session.showLogin();

        expect(h.tokens.version, version + 1);
        expect(h.session.isAuthenticated, isFalse);
        _expectNoScope(h, old);

        await h.login();
        expect(identical(_scope(h), old), isFalse);
      },
    );

    test(
      'external coordinator lifecycle invalidates scope synchronously',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);

        h.tokens.beginLifecycle();

        _expectNoScope(h, old);
        expect(h.session.isAuthenticated, isFalse);

        await h.login();
        expect(identical(_scope(h), old), isFalse);
      },
    );

    test(
      'controller disposal makes all scope queries safely invalid',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final notifications = h.notifications;

        h.disposeController();

        _expectNoScope(h, old);
        expect(h.notifications, notifications);
      },
    );
  });

  group('Logout, cleanup and stale Logout results', () {
    test(
      'Logout revokes before cleanup and duplicate Logout stays scope-free',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final notifications = h.notifications;

        final deletion = h.gate();
        final remote = h.gate();
        h.storage.pauseClear = deletion;
        h.logoutReply = _Reply(body: const {}, gate: remote);

        final original = h.session.logout();
        final checked = h.track(original);

        // These assertions occur before the first test-side await.
        _expectNoScope(h, old);
        expect(h.session.isAuthenticated, isFalse);

        final duplicate = h.session.logout();
        h.track(duplicate);
        expect(identical(original, duplicate), isTrue);

        await deletion.reached;
        await remote.reached;
        _expectNoScope(h, old);

        deletion.release();
        remote.release();
        await checked;

        _expectNoScope(h, old);
        expect(h.storage.clearCalls, 1);
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        expect(h.notifications, notifications + 2);
      },
    );

    for (final storageFailure in [false, true]) {
      test('${storageFailure ? 'storageFailure' : 'suppressed'} '
          'cleanup and retry never revive scope', () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);

        h.storage
          ..leaveRefresh = !storageFailure
          ..failReadsAfterClear = storageFailure;

        await h.logout();

        expect(
          h.session.status,
          storageFailure
              ? SessionStatus.storageFailure
              : SessionStatus.suppressed,
        );
        _expectNoScope(h, old);

        final before = _snapshot(h);
        h.session.showLogin();
        expect(await h.signIn(asB: true), isFalse);
        expect(_snapshot(h), equals(before));

        h.storage
          ..leaveRefresh = false
          ..failReadsAfterClear = false;

        final deletion = h.gate();
        h.storage.pauseClear = deletion;
        final version = h.tokens.version;
        final retry = h.track(h.session.retryLogoutCleanup());

        await deletion.reached;
        _expectNoScope(h, old);
        expect(h.tokens.version, version);

        deletion.release();
        await retry;

        _expectNoScope(h, old);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));

        await h.login();
        expect(identical(_scope(h), old), isFalse);
      });
    }

    test(
      'late old Logout cannot revoke a newer accepted account scope',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);

        final remote = h.gate();
        h.logoutReply = _Reply(body: const {}, gate: remote);

        final oldOutcome = expectLater(h.logout(), _obsolete);

        await remote.reached;
        await h.waitForVerifiedLocalCleanup();
        _expectNoScope(h, old);

        // Public flow already exercised by existing secure-logout tests:
        // abandon only after local cleanup has actually been verified.
        h.session.showLogin();
        await h.login(asB: true);

        final current = _scope(h);
        final before = _snapshot(h);

        remote.release();
        await oldOutcome;

        expect(identical(_scope(h), current), isTrue);
        expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
        expect(_snapshot(h), equals(before));
      },
    );
  });

  group('Verified role changes', () {
    for (final roles in [
      ['driver', 'provider', 'driver'],
      ['provider', 'driver', 'provider'],
      ['driver', 'admin', 'driver'],
    ]) {
      test('${roles.join(' -> ')} never revives a revoked scope', () async {
        final h = _Harness(role: roles.first);
        await h.login();

        final original = _scope(h);
        final previousScopes = <ProfileAccountScope>[original];
        final version = h.tokens.version;
        final initialRevision = h.tokens.activeCredentialSnapshot!.revision;

        for (final role in roles.skip(1)) {
          h.renewedIdentityReply = _Reply(body: {...h.accountA, 'role': role});
          await h.renew();

          expect(h.session.isAuthenticated, isTrue);
          expect(h.session.currentUser?.role, role);
          expect(h.tokens.version, version);

          for (final previous in previousScopes) {
            expect(h.session.isProfileAccountScopeCurrent(previous), isFalse);
          }

          if (role == 'admin') {
            _expectNoScope(h, original);
          } else {
            final current = _scope(h);
            expect(
              previousScopes.any((scope) => identical(scope, current)),
              isFalse,
            );
            previousScopes.add(current);
          }
        }

        expect(
          h.tokens.activeCredentialSnapshot?.revision,
          initialRevision + 2,
        );
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(2));
        expect(h.callsAt(ApiConfig.meEndpoint), hasLength(3));
        expect(h.session.isProfileAccountScopeCurrent(original), isFalse);
      });
    }

    test('role-change notification already exposes the new scope', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);
      final notifications = h.notifications;

      ProfileAccountScope? observed;
      bool? oldWasCurrent;
      var observations = 0;

      void listener() {
        if (h.session.currentUser?.role == 'provider') {
          observations++;
          observed = h.session.captureProfileAccountScope();
          oldWasCurrent = h.session.isProfileAccountScopeCurrent(old);
        }
      }

      h.session.addListener(listener);
      h.renewedIdentityReply = _Reply(
        body: {...h.accountA, 'role': 'provider'},
      );

      await h.renew();
      h.session.removeListener(listener);

      expect(observations, 1);
      expect(observed, isNotNull);
      expect(identical(observed, _scope(h)), isTrue);
      expect(oldWasCurrent, isFalse);
      expect(h.notifications, notifications + 1);
    });
  });

  group('Renewal and mutation preservation', () {
    for (final role in ['driver', 'provider']) {
      test(
        '$role renewal preserves scope while ordinary fields change',
        () async {
          final h = _Harness(role: role);
          await h.login();
          final scope = _scope(h);
          final version = h.tokens.version;
          final revision = h.tokens.activeCredentialSnapshot!.revision;
          final notifications = h.notifications;
          var lifecycleNotifications = 0;

          h.tokens.addListener(() => lifecycleNotifications++);

          h.renewedIdentityReply = _Reply(
            body: {
              ...h.accountA,
              'username': 'updated_fictional_scope_name',
              'email': 'updated@example.test',
              'phone_number': '0000000001',
              'profile_image': _newImage,
            },
          );

          await h.renew();

          expect(identical(_scope(h), scope), isTrue);
          expect(h.tokens.version, version);
          expect(h.tokens.activeCredentialSnapshot?.revision, revision + 1);
          expect(lifecycleNotifications, 0);
          expect(
            h.session.currentUser?.username,
            'updated_fictional_scope_name',
          );
          expect(h.session.currentUser?.email, 'updated@example.test');
          expect(h.session.currentUser?.phoneNumber, '0000000001');
          expect(h.session.currentUser?.profileImage, _newImage);
          expect(h.notifications, notifications + 1);
          expect(h.storage.clearCalls, 0);
        },
      );
    }

    test(
      'temporary credential replacement does not invalidate scope',
      () async {
        final h = _Harness();
        await h.login();
        final scope = _scope(h);
        final write = h.gate();
        h.storage.pauseAccessWrite = write;

        final renewal = h.renew();
        await write.reached;

        expect(h.tokens.activeTokens, isNull);
        expect(h.session.isAuthenticated, isTrue);
        final before = _snapshot(h);

        for (var index = 0; index < 5; index++) {
          expect(identical(_scope(h), scope), isTrue);
        }

        expect(_snapshot(h), equals(before));

        write.release();
        await renewal;
        expect(identical(_scope(h), scope), isTrue);
      },
    );

    final temporaryFailures = [
      const _Reply(failure: DioExceptionType.connectionError),
      const _Reply(failure: DioExceptionType.connectionTimeout),
      const _Reply(failure: DioExceptionType.receiveTimeout),
      const _Reply(status: 429),
      const _Reply(status: 500),
      const _Reply(status: 503),
    ];

    for (final stage in ['refresh', 'identity']) {
      for (final reply in temporaryFailures) {
        test(
          '$stage ${reply.failure?.name ?? reply.status} preserves scope',
          () async {
            final h = _Harness();
            await h.login();
            final scope = _scope(h);
            final version = h.tokens.version;
            final revision = h.tokens.activeCredentialSnapshot!.revision;
            final notifications = h.notifications;
            final storageEvents = List<String>.from(h.storage.events);

            if (stage == 'refresh') {
              h.refreshReply = reply;
            } else {
              h.renewedIdentityReply = reply;
            }

            await expectLater(
              h.renew(),
              _apiFailure(reply.failure == null ? reply.status : null),
            );

            expect(identical(_scope(h), scope), isTrue);
            expect(h.session.isAuthenticated, isTrue);
            expect(h.tokens.version, version);
            expect(h.tokens.activeCredentialSnapshot?.revision, revision);
            expect(h.storage.events, storageEvents);
            expect(h.storage.clearCalls, 0);
            expect(h.notifications, notifications);
          },
        );
      }
    }

    for (final removal in [false, true]) {
      test(
        '${removal ? 'removal' : 'upload'} busy/success preserves scope',
        () async {
          final h = _Harness();
          await h.login();
          final scope = _scope(h);
          final gate = h.gate();
          final notifications = h.notifications;
          final storageEvents = List<String>.from(h.storage.events);
          final revision = h.tokens.activeCredentialSnapshot!.revision;

          h.imageReply = _Reply(
            body: {
              'user': {
                ...h.accountA,
                'profile_image': removal ? null : _newImage,
              },
            },
            gate: gate,
          );

          final mutation = removal ? h.remove() : h.upload();
          await gate.reached;

          expect(h.session.isUpdatingProfileImage, isTrue);
          expect(h.session.canMutateProfileImage, isFalse);
          expect(identical(_scope(h), scope), isTrue);

          final before = _snapshot(h);
          expect(h.session.isProfileAccountScopeCurrent(scope), isTrue);
          expect(_snapshot(h), equals(before));

          gate.release();
          expect(await mutation, isTrue);

          expect(identical(_scope(h), scope), isTrue);
          expect(
            h.session.currentUser?.profileImage,
            removal ? null : _newImage,
          );
          expect(h.tokens.activeCredentialSnapshot?.revision, revision);
          expect(h.storage.events, storageEvents);
          expect(h.notifications, notifications + 2);
          expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
          expect(h.runtimeCallbacks, 0);
        },
      );
    }

    for (final removal in [false, true]) {
      for (final reply in [
        const _Reply(status: 400),
        const _Reply(status: 401),
        const _Reply(status: 403),
        const _Reply(status: 429),
        const _Reply(status: 503),
        const _Reply(failure: DioExceptionType.receiveTimeout),
      ]) {
        test(
          '${removal ? 'DELETE' : 'PATCH'} '
          '${reply.failure?.name ?? reply.status} error preserves scope',
          () async {
            final h = _Harness();
            await h.login();
            final scope = _scope(h);
            final version = h.tokens.version;
            final revision = h.tokens.activeCredentialSnapshot!.revision;
            h.imageReply = reply;

            expect(await (removal ? h.remove() : h.upload()), isFalse);

            expect(identical(_scope(h), scope), isTrue);
            expect(h.session.isAuthenticated, isTrue);
            expect(h.session.profileImageError, isNotNull);
            expect(h.tokens.version, version);
            expect(h.tokens.activeCredentialSnapshot?.revision, revision);
            expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));
            expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
            expect(h.runtimeCallbacks, 0);
          },
        );
      }
    }

    test(
      'local image validation failure preserves scope without dispatch',
      () async {
        final h = _Harness();
        await h.login();
        final scope = _scope(h);

        expect(await h.upload(bytes: Uint8List(0)), isFalse);

        expect(identical(_scope(h), scope), isTrue);
        expect(h.session.profileImageError, isNotNull);
        expect(h.callsAt(ApiConfig.profileImageEndpoint), isEmpty);
      },
    );
  });

  group('Rejected sessions and password reset', () {
    for (final mismatch in [false, true]) {
      test('${mismatch ? 'identity mismatch' : 'refresh rejection'} '
          'revokes scope before cleanup completes', () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final deletion = h.gate();
        h.storage.pauseClear = deletion;

        if (mismatch) {
          h.renewedIdentityReply = _Reply(body: h.accountB);
        } else {
          h.refreshReply = const _Reply(status: 401);
        }

        final checked = expectLater(
          h.renew(),
          mismatch
              ? throwsA(isA<SessionIdentityMismatchException>())
              : _apiFailure(401),
        );

        await deletion.reached;

        expect(h.session.status, SessionStatus.checking);
        expect(h.session.isAuthenticated, isFalse);
        _expectNoScope(h, old);

        deletion.release();
        await checked;

        _expectNoScope(h, old);
        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
      });
    }

    test('runtime token-commit storage recovery revokes scope', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);
      h.storage.failNextAccessWrite = true;

      await expectLater(h.renew(), throwsA(isA<SessionStorageException>()));

      expect(h.session.status, SessionStatus.storageFailure);
      expect(h.session.isAuthenticated, isFalse);
      _expectNoScope(h, old);
      expect(h.storage.clearCalls, 0);
      expect(h.storage.marker, isTrue);
      expect(h.storage.refresh, _refreshA);
    });

    test(
      'password-reset lifecycle revokes scope before response completes',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final gate = h.gate();
        h.resetReply = _Reply(
          body: const {'message': 'Fictional reset confirmed.'},
          gate: gate,
        );

        final reset = h.track(
          h.auth.confirmPasswordReset(
            uid: 'fictional-uid-reference',
            token: 'fictional-reset-reference',
            newPassword: 'fictional-password-input',
            newPasswordConfirm: 'fictional-password-input',
          ),
        );

        _expectNoScope(h, old);
        await gate.reached;
        _expectNoScope(h, old);

        gate.release();
        final result = await reset;

        expect(result.localTokensCleared, isTrue);
        _expectNoScope(h, old);
        expect(h.session.isAuthenticated, isFalse);
      },
    );
  });

  group('Obsolete completions cannot change a newer scope', () {
    test(
      'old renewal cannot revoke or replace newer Account B scope',
      () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final identity = h.gate();
        h.renewedIdentityReply = _Reply(body: h.accountA, gate: identity);

        final checked = expectLater(h.renew(), _obsolete);
        await identity.reached;

        await h.login(asB: true);
        final current = _scope(h);
        final before = _snapshot(h);

        identity.release();
        await checked;

        expect(identical(_scope(h), current), isTrue);
        expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
        expect(_snapshot(h), equals(before));
      },
    );

    for (final restoration in [false, true]) {
      test('old ${restoration ? 'restoration' : 'Login'} '
          'cannot recreate scope after a newer Login', () async {
        final h = _Harness();
        await h.login();
        final old = _scope(h);
        final identity = h.gate();
        h.savedIdentityReply = _Reply(body: h.accountA, gate: identity);

        final Future<void> oldOutcome;

        if (restoration) {
          oldOutcome = h.restore();
        } else {
          oldOutcome = h.signIn().then<void>((accepted) {
            expect(accepted, isFalse);
          });
        }

        await identity.reached;
        _expectNoScope(h, old);

        // Legitimate public cancellation/navigation flow; no private
        // attempt or lifecycle values are assigned by the fixture.
        h.session.showLogin();
        await h.login(asB: true);

        final current = _scope(h);
        final before = _snapshot(h);

        identity.release();
        await oldOutcome;

        expect(identical(_scope(h), current), isTrue);
        expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
        expect(_snapshot(h), equals(before));
      });
    }

    test('old image response cannot affect newer account scope', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);
      final image = h.gate();
      h.imageReply = _Reply(
        body: {
          'user': {...h.accountA, 'profile_image': _newImage},
        },
        gate: image,
      );

      final mutation = h.upload();
      await image.reached;

      await h.login(asB: true);
      final current = _scope(h);
      final before = _snapshot(h);

      image.release();
      expect(await mutation, isFalse);

      expect(identical(_scope(h), current), isTrue);
      expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
      expect(_snapshot(h), equals(before));
    });

    test('disposed controller cannot issue scope from late renewal', () async {
      final h = _Harness();
      await h.login();
      final old = _scope(h);
      final identity = h.gate();
      h.renewedIdentityReply = _Reply(body: h.accountA, gate: identity);

      final checked = expectLater(h.renew(), _obsolete);
      await identity.reached;

      final notifications = h.notifications;
      h.disposeController();
      _expectNoScope(h, old);

      identity.release();
      await checked;

      _expectNoScope(h, old);
      expect(h.notifications, notifications);
      // Disposal is not asserted to delete or revoke persisted tokens.
    });
  });

  group('Notification ordering and reentrancy', () {
    test(
      'successful acceptance listener sees an already-valid scope',
      () async {
        final h = _Harness();
        ProfileAccountScope? observed;
        var acceptedNotifications = 0;

        void listener() {
          if (h.session.isAuthenticated && !h.session.isLoading) {
            acceptedNotifications++;
            observed = h.session.captureProfileAccountScope();
          }
        }

        h.session.addListener(listener);
        await h.login();
        h.session.removeListener(listener);

        expect(acceptedNotifications, 1);
        expect(identical(observed, _scope(h)), isTrue);
        expect(h.notifications, 2);
      },
    );

    test('acceptance listener Logout revokes the just-issued scope', () async {
      final h = _Harness();
      var started = false;
      ProfileAccountScope? observed;
      Future<void>? logout;
      bool? currentImmediatelyAfterLogout;

      void listener() {
        if (!started && h.session.isAuthenticated && !h.session.isLoading) {
          started = true;
          observed = h.session.captureProfileAccountScope();
          logout = h.logout();
          currentImmediatelyAfterLogout = h.session
              .isProfileAccountScopeCurrent(observed);
        }
      }

      h.session.addListener(listener);

      expect(await h.signIn(), isTrue);
      expect(logout, isNotNull);
      await logout!;

      h.session.removeListener(listener);

      expect(observed, isNotNull);
      expect(currentImmediatelyAfterLogout, isFalse);
      _expectNoScope(h, observed);
      expect(h.session.logoutResult?.localCleanupVerified, isTrue);
      expect(h.notifications, 4);
      expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
    });

    test(
      'acceptance listener can start newer Login without old resurrection',
      () async {
        final h = _Harness();
        var started = false;
        ProfileAccountScope? firstScope;
        Future<bool>? newerLogin;

        void listener() {
          if (!started && h.session.isAuthenticated && !h.session.isLoading) {
            started = true;
            firstScope = h.session.captureProfileAccountScope();
            newerLogin = h.signIn(asB: true);
          }
        }

        h.session.addListener(listener);

        expect(await h.signIn(), isTrue);
        expect(newerLogin, isNotNull);
        expect(await newerLogin!, isTrue);

        h.session.removeListener(listener);

        final current = _scope(h);
        expect(firstScope, isNotNull);
        expect(identical(current, firstScope), isFalse);
        expect(h.session.isProfileAccountScopeCurrent(firstScope), isFalse);
        expect(h.session.currentUser?.id, 202);
        expect(h.notifications, 5);
        expect(h.callsAt(ApiConfig.loginEndpoint), hasLength(2));
        expect(h.callsAt(ApiConfig.meEndpoint), hasLength(2));
      },
    );

    test(
      'renewal listener Logout cannot leave renewed role scope valid',
      () async {
        final h = _Harness();
        await h.login();
        final original = _scope(h);
        var started = false;
        ProfileAccountScope? renewedScope;
        Future<void>? logout;

        void listener() {
          if (!started &&
              h.session.isAuthenticated &&
              h.session.currentUser?.role == 'provider') {
            started = true;
            renewedScope = h.session.captureProfileAccountScope();
            logout = h.logout();
          }
        }

        h.session.addListener(listener);
        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'role': 'provider'},
        );

        await expectLater(h.renew(), _obsolete);
        expect(logout, isNotNull);
        await logout!;

        h.session.removeListener(listener);

        expect(renewedScope, isNotNull);
        expect(identical(renewedScope, original), isFalse);
        _expectNoScope(h, original);
        expect(h.session.isProfileAccountScopeCurrent(renewedScope), isFalse);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
      },
    );
  });
}
