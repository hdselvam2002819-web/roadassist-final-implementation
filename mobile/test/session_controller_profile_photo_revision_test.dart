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

// Fictional labels only. None are real JWTs or account credentials.
const _accessA = 'photo-revision-fixture-access-a';
const _refreshA = 'photo-revision-fixture-refresh-a';
const _renewedA = 'photo-revision-fixture-renewed-a';
const _accessB = 'photo-revision-fixture-access-b';
const _refreshB = 'photo-revision-fixture-refresh-b';

const _oldImage = '/media/profile_images/revision_old.png';
const _newImage = '/media/profile_images/revision_new.png';
const _remoteImage = '/media/profile_images/revision_remote.png';
const _private = 'fictional-private-revision-marker';

const _limit = Duration(seconds: 5);

Map<String, dynamic> _account({
  int id = 101,
  String role = 'driver',
  String? image = _oldImage,
}) {
  return {
    'id': id,
    'username': 'fictional_revision_user_$id',
    'email': 'revision$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': image,
  };
}

Uint8List _imageBytes() {
  // Controller/service tests only; no image decoder or backend is involved.
  return Uint8List.fromList(utf8.encode('fictional-image-content'));
}

Matcher get _obsolete => throwsA(isA<ObsoleteSessionOperation>());

Matcher _apiFailure(int? status) {
  return throwsA(
    isA<ApiException>().having(
      (error) => error.statusCode,
      'HTTP status',
      status,
    ),
  );
}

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

  bool failReads = false;
  bool failVerificationAfterClear = false;
  bool leaveRefresh = false;

  _Gate? pauseAccessWrite;
  _Gate? pauseClear;

  int clearCalls = 0;
  final events = <String>[];

  void _checkRead() {
    if (failReads || (failVerificationAfterClear && clearCalls > 0)) {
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
    _checkRead();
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

    // Consume multipart bodies entirely in memory.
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

typedef _View = ({
  int revision,
  int? userId,
  String? role,
  String? image,
  bool busy,
  bool authenticated,
  ProfileAccountScope? scope,
});

class _Harness {
  _Harness({String role = 'driver', String? image = _oldImage})
    : accountA = _account(role: role, image: image),
      accountB = _account(id: 202, role: 'provider') {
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

    api = ApiClient(storage, dio: dio);
    auth = AuthService(api, storage);
    profile = ProfileService(api);
    session = SessionController(auth, profileService: profile);

    session.addListener(() {
      notifications++;

      final user = session.currentUser;

      views.add((
        revision: session.acceptedProfilePhotoRevision,
        userId: user?.id,
        role: user?.role,
        image: user?.profileImage,
        busy: session.isUpdatingProfileImage,
        authenticated: session.isAuthenticated,
        scope: session.captureProfileAccountScope(),
      ));
    });

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbacks++;
      return session.renewAuthenticatedSession(version: version);
    });

    addTearDown(close);
  }

  final storage = _MemoryStorage();
  final Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;

  late final Dio dio;
  late final _Adapter adapter;
  late final ApiClient api;
  late final AuthService auth;
  late final ProfileService profile;
  late final SessionController session;

  _Reply? loginReply;
  _Reply? savedIdentityReply;
  _Reply? refreshReply;
  _Reply? renewedIdentityReply;
  _Reply? logoutReply;

  final imageReplies = <_Reply>[];

  int notifications = 0;
  int runtimeCallbacks = 0;
  final views = <_View>[];
  final unexpectedRequests = <String>[];

  final _gates = <_Gate>[];
  final _settled = <Future<void>>[];

  bool _controllerDisposed = false;
  bool _closed = false;

  SessionTokenCoordinator get tokens => api.sessionTokens;

  int get revision => session.acceptedProfilePhotoRevision;

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);

    // A completion listener may start work while teardown drains futures.
    if (_closed) {
      result.release();
    }

    return result;
  }

  Future<T> track<T>(Future<T> work) {
    final originalObserved = work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    final guarded = work.timeout(_limit);

    final guardedObserved = guarded.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );

    // A timeout settles the wrapper, not necessarily the original work.
    // Teardown must release gates and drain both.
    _settled.addAll([originalObserved, guardedObserved]);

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

  void seedSavedSession({bool refreshOnly = false}) {
    storage
      ..access = refreshOnly ? null : _accessA
      ..refresh = _refreshA
      ..marker = false;
  }

  Future<void> restore() => track(session.restoreSession());

  Future<void> renew() {
    return track(session.renewAuthenticatedSession(version: tokens.version));
  }

  Future<void> logout() => track(session.logout());

  Future<bool> upload({
    Uint8List? bytes,
    String fileName = 'fictional_revision.png',
  }) {
    return track(
      session.uploadProfileImage(
        bytes: bytes ?? _imageBytes(),
        fileName: fileName,
      ),
    );
  }

  Future<bool> remove() => track(session.removeProfileImage());

  Future<bool> mutate({required bool removal}) {
    return removal ? remove() : upload();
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
    // Freeze the response before pausing. A later fixture update cannot
    // turn an old response into a new account's response.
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
        throw StateError('Unexpected fictional image authorization.');
      }

      final reply = imageReplies.isNotEmpty
          ? imageReplies.removeAt(0)
          : _Reply(
              body: {
                'user': {
                  ...account,
                  'profile_image': method == 'DELETE' ? null : _newImage,
                },
              },
            );

      return _apply(options, reply);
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
        const _Reply(body: {'message': 'Fictional password reset confirmed.'}),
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
      var drained = 0;

      // Completion listeners may add more tracked work.
      while (drained < _settled.length) {
        final batch = _settled.sublist(drained);
        drained = _settled.length;
        await Future.wait<void>(batch).timeout(_limit);
      }

      expect(unexpectedRequests, isEmpty);
    } finally {
      disposeController();
      tokens.dispose();
      dio.close(force: true);
    }
  }
}

Map<String, dynamic> _imageBody(_Harness h, {String? image = _newImage}) {
  final user = h.session.currentUser;

  if (user == null || !h.session.isAuthenticated) {
    throw StateError(
      'An accepted account is required to build an image response fixture.',
    );
  }

  // Snapshot scalar values now. Never read currentUser after a gate opens.
  return {
    'user': {
      'id': user.id,
      'username': user.username,
      'email': user.email,
      'role': user.role,
      'phone_number': user.phoneNumber,
      'is_email_verified': user.isEmailVerified,
      'profile_image': image,
    },
  };
}

ProfileAccountScope _scope(_Harness h) {
  final result = h.session.captureProfileAccountScope();

  expect(result, isNotNull);
  expect(h.session.isProfileAccountScopeCurrent(result), isTrue);

  return result!;
}

Map<String, Object?> _authState(_Harness h) {
  return {
    'version': h.tokens.version,
    'credentialRevision': h.tokens.activeCredentialSnapshot?.revision,
    'acceptedPair': h.tokens.activeTokens,
    'access': h.storage.access,
    'refresh': h.storage.refresh,
    'marker': h.storage.marker,
    'clearCalls': h.storage.clearCalls,
    'storageEvents': List<String>.from(h.storage.events),
    'runtimeCallbacks': h.runtimeCallbacks,
  };
}

Map<String, Object?> _snapshot(_Harness h) {
  return {
    ..._authState(h),
    'photoRevision': h.revision,
    'user': h.session.currentUser,
    'status': h.session.status,
    'loading': h.session.isLoading,
    'error': h.session.errorMessage,
    'profileBusy': h.session.isUpdatingProfileImage,
    'profileError': h.session.profileImageError,
    'scope': h.session.captureProfileAccountScope(),
    'logoutResult': h.session.logoutResult,
    'notifications': h.notifications,
    'requests': h.adapter.calls.map((call) => call.summary).toList(),
  };
}

void _expectGetterPure(_Harness h, int expected) {
  final before = _snapshot(h);

  for (var index = 0; index < 25; index++) {
    expect(h.session.acceptedProfilePhotoRevision, expected);
  }

  expect(_snapshot(h), equals(before));
}

void _expectCounts(
  _Harness h, {
  int login = 1,
  int me = 1,
  int refresh = 0,
  int image = 0,
  int logout = 0,
  int reset = 0,
}) {
  expect(h.callsAt(ApiConfig.loginEndpoint), hasLength(login));
  expect(h.callsAt(ApiConfig.meEndpoint), hasLength(me));
  expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(refresh));
  expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(image));
  expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(logout));
  expect(h.callsAt(ApiConfig.passwordResetConfirmEndpoint), hasLength(reset));

  expect(
    h.adapter.calls,
    hasLength(login + me + refresh + image + logout + reset),
  );
  expect(h.unexpectedRequests, isEmpty);
}

Future<({Future<bool> result, _Gate gate})> _pausedMutation(
  _Harness h, {
  bool removal = false,
  String? image = _newImage,
  _Reply? failure,
}) async {
  final gate = h.gate();

  h.imageReplies.add(
    _Reply(
      status: failure?.status ?? 200,
      body: failure?.body ?? _imageBody(h, image: removal ? null : image),
      failure: failure?.failure,
      gate: gate,
    ),
  );

  final result = h.mutate(removal: removal);
  await gate.reached;

  return (result: result, gate: gate);
}

void main() {
  group('Initial state and authentication publication', () {
    test('revision starts at zero and getter is pure', () {
      final h = _Harness();

      expect(identical(h.auth.sessionTokens, h.tokens), isTrue);
      expect(identical(h.tokens.storage, h.storage), isTrue);

      _expectGetterPure(h, 0);

      expect(h.notifications, 0);
      expect(h.storage.events, isEmpty);
      _expectCounts(h, login: 0, me: 0);
    });

    for (final role in ['driver', 'provider']) {
      for (final stage in ['login', 'identity']) {
        test(
          '$role pending $stage stays zero and accepted Login increments once',
          () async {
            final h = _Harness(role: role);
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

            final pending = h.signIn();
            await gate.reached;

            expect(h.session.isLoading, isTrue);
            expect(h.session.currentUser, isNull);
            expect(h.notifications, 1);
            _expectGetterPure(h, 0);

            gate.release();
            expect(await pending, isTrue);

            expect(h.revision, 1);
            expect(h.notifications, 2);
            expect(h.views.last.revision, 1);
            expect(h.views.last.userId, 101);
            expect(h.views.last.role, role);
            expect(h.views.last.authenticated, isTrue);
            expect(identical(h.views.last.scope, _scope(h)), isTrue);

            _expectGetterPure(h, 1);
            _expectCounts(h);
          },
        );
      }
    }

    for (final role in ['admin', 'unexpected', 'Driver', '']) {
      test(
        'accepted role "$role" increments without granting Profile scope',
        () async {
          final h = _Harness(role: role);
          await h.login();

          expect(h.revision, 1);
          expect(h.session.currentUser?.role, role);
          expect(h.session.captureProfileAccountScope(), isNull);
          expect(h.session.canMutateProfileImage, isFalse);
          expect(h.notifications, 2);

          final before = _snapshot(h);
          expect(await h.upload(), isFalse);
          expect(await h.remove(), isFalse);
          expect(_snapshot(h), equals(before));

          _expectCounts(h);
        },
      );
    }

    for (final kind in [
      'login rejected',
      'login unavailable',
      'malformed login',
      'identity rejected',
      'malformed identity',
      'unverified identity',
    ]) {
      test('$kind does not increment', () async {
        final h = _Harness();

        switch (kind) {
          case 'login rejected':
            h.loginReply = const _Reply(status: 401);
            break;
          case 'login unavailable':
            h.loginReply = const _Reply(status: 503);
            break;
          case 'malformed login':
            h.loginReply = const _Reply(body: {});
            break;
          case 'identity rejected':
            h.savedIdentityReply = const _Reply(status: 401);
            break;
          case 'malformed identity':
            h.savedIdentityReply = const _Reply(body: {'id': 101});
            break;
          case 'unverified identity':
            h.accountA['is_email_verified'] = false;
            break;
        }

        expect(await h.signIn(), isFalse);
        expect(h.revision, 0);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.notifications, 2);

        final noIdentityRequest =
            kind == 'login rejected' ||
            kind == 'login unavailable' ||
            kind == 'malformed login';

        _expectCounts(h, me: noIdentityRequest ? 0 : 1);
      });
    }

    for (final role in ['driver', 'provider']) {
      for (final mode in ['saved access', 'expired access', 'refresh only']) {
        test('$role $mode restoration increments exactly once', () async {
          final h = _Harness(role: role);
          h.seedSavedSession(refreshOnly: mode == 'refresh only');

          final gate = h.gate();

          if (mode == 'saved access') {
            h.savedIdentityReply = _Reply(body: h.accountA, gate: gate);
          } else {
            if (mode == 'expired access') {
              h.savedIdentityReply = const _Reply(status: 401);
            }

            h.renewedIdentityReply = _Reply(body: h.accountA, gate: gate);
          }

          final restoration = h.restore();
          await gate.reached;

          expect(h.session.isLoading, isTrue);
          expect(h.notifications, 1);
          _expectGetterPure(h, 0);

          gate.release();
          await restoration;

          expect(h.session.isAuthenticated, isTrue);
          expect(h.revision, 1);
          expect(h.notifications, 2);
          expect(h.views.last.revision, 1);
          expect(h.views.last.userId, 101);
          expect(identical(h.views.last.scope, _scope(h)), isTrue);

          _expectCounts(
            h,
            login: 0,
            me: mode == 'expired access' ? 2 : 1,
            refresh: mode == 'saved access' ? 0 : 1,
          );
        });
      }
    }

    for (final kind in [
      'missing',
      'suppressed',
      'rejected',
      'unverified',
      'temporary',
      'malformed',
      'storage failure',
      'missing refresh',
    ]) {
      test('$kind restoration does not increment', () async {
        final h = _Harness();

        if (kind != 'missing') {
          h.seedSavedSession();
        }

        SessionStatus expectedStatus = SessionStatus.signedOut;

        switch (kind) {
          case 'suppressed':
            h.storage.marker = true;
            expectedStatus = SessionStatus.suppressed;
            break;
          case 'rejected':
            h.savedIdentityReply = const _Reply(status: 401);
            h.refreshReply = const _Reply(status: 401);
            break;
          case 'unverified':
            h.accountA['is_email_verified'] = false;
            break;
          case 'temporary':
            h.savedIdentityReply = const _Reply(status: 503);
            expectedStatus = SessionStatus.temporaryFailure;
            break;
          case 'malformed':
            h.savedIdentityReply = const _Reply(body: {'id': 101});
            expectedStatus = SessionStatus.temporaryFailure;
            break;
          case 'storage failure':
            h.storage.failReads = true;
            expectedStatus = SessionStatus.storageFailure;
            break;
          case 'missing refresh':
            h.storage.refresh = null;
            expectedStatus = SessionStatus.storageFailure;
            break;
        }

        await h.restore();

        expect(h.revision, 0);
        expect(h.session.status, expectedStatus);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.notifications, 2);

        _expectGetterPure(h, 0);

        final meCount = switch (kind) {
          'rejected' || 'temporary' || 'malformed' => 1,
          'unverified' => 2,
          _ => 0,
        };

        final refreshCount = kind == 'rejected' || kind == 'unverified' ? 1 : 0;

        _expectCounts(h, login: 0, me: meCount, refresh: refreshCount);
      });
    }

    test(
      'same-account re-login increments for each accepted session',
      () async {
        final h = _Harness();
        await h.login();

        final oldScope = _scope(h);
        final version = h.tokens.version;
        final notifications = h.notifications;

        await h.login();

        expect(h.revision, 2);
        expect(h.tokens.version, version + 1);
        expect(h.notifications, notifications + 3);
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
        expect(identical(_scope(h), oldScope), isFalse);

        _expectCounts(h, login: 2, me: 2);
      },
    );

    test(
      'failed re-login does not increment or revive previous scope',
      () async {
        final h = _Harness();
        await h.login();

        final oldScope = _scope(h);
        final notifications = h.notifications;

        h.loginReply = const _Reply(status: 401);

        expect(await h.signIn(), isFalse);
        expect(h.revision, 1);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
        expect(h.notifications, notifications + 3);

        _expectCounts(h, login: 2);
      },
    );
  });

  group('Accepted image publication', () {
    for (final scenario in [
      (name: 'new upload', removal: false, before: _oldImage, after: _newImage),
      (
        name: 'same-URL upload',
        removal: false,
        before: _oldImage,
        after: _oldImage,
      ),
      (name: 'removal', removal: true, before: _oldImage, after: null),
      (name: 'already-null removal', removal: true, before: null, after: null),
    ]) {
      test('${scenario.name} increments once at completion', () async {
        final h = _Harness(image: scenario.before);
        await h.login();

        final scope = _scope(h);
        final authBefore = _authState(h);
        final notifications = h.notifications;
        final viewStart = h.views.length;

        final pending = await _pausedMutation(
          h,
          removal: scenario.removal,
          image: scenario.after,
        );

        expect(h.revision, 1);
        expect(h.session.isUpdatingProfileImage, isTrue);
        expect(h.notifications, notifications + 1);
        expect(h.views.last.busy, isTrue);
        expect(h.views.last.revision, 1);
        expect(h.views.last.image, scenario.before);

        _expectGetterPure(h, 1);

        final beforeDuplicates = _snapshot(h);
        expect(await h.upload(), isFalse);
        expect(await h.remove(), isFalse);
        expect(_snapshot(h), equals(beforeDuplicates));

        pending.gate.release();
        expect(await pending.result, isTrue);

        expect(h.revision, 2);
        expect(h.session.currentUser?.profileImage, scenario.after);
        expect(h.session.isUpdatingProfileImage, isFalse);
        expect(h.notifications, notifications + 2);
        expect(identical(_scope(h), scope), isTrue);
        expect(_authState(h), equals(authBefore));

        final mutationViews = h.views.sublist(viewStart);

        expect(mutationViews, hasLength(2));
        expect(mutationViews.first.revision, 1);
        expect(mutationViews.first.busy, isTrue);
        expect(mutationViews.last.revision, 2);
        expect(mutationViews.last.image, scenario.after);
        expect(mutationViews.last.busy, isFalse);
        expect(mutationViews.last.authenticated, isTrue);

        _expectCounts(h, image: 1);
      });
    }

    for (final invalid in ['empty', 'oversized', 'extension']) {
      test(
        'local $invalid validation does not increment or dispatch',
        () async {
          final h = _Harness();
          await h.login();

          final authBefore = _authState(h);
          final notifications = h.notifications;

          final bytes = switch (invalid) {
            'empty' => Uint8List(0),
            'oversized' => Uint8List(ProfileService.maxProfileImageBytes + 1),
            _ => _imageBytes(),
          };

          expect(
            await h.upload(
              bytes: bytes,
              fileName: invalid == 'extension'
                  ? 'fictional.gif'
                  : 'fictional.png',
            ),
            isFalse,
          );

          expect(h.revision, 1);
          expect(h.session.currentUser?.profileImage, _oldImage);
          expect(h.session.profileImageError, isNotNull);
          expect(h.notifications, notifications + 2);
          expect(_authState(h), equals(authBefore));

          _expectCounts(h);
        },
      );
    }

    for (final removal in [false, true]) {
      for (final kind in [
        'timeout',
        'connection',
        '400',
        '401',
        '403',
        '429',
        '500',
        '503',
        'malformed',
        'wrong ID',
        'wrong role',
        'unverified',
      ]) {
        test(
          '${removal ? 'DELETE' : 'PATCH'} $kind does not increment',
          () async {
            final h = _Harness();
            await h.login();

            final authBefore = _authState(h);
            final userBefore = h.session.currentUser;
            final notifications = h.notifications;
            final expectedImage = removal ? null : _newImage;

            late final _Reply reply;

            switch (kind) {
              case 'timeout':
                reply = const _Reply(failure: DioExceptionType.receiveTimeout);
                break;
              case 'connection':
                reply = const _Reply(failure: DioExceptionType.connectionError);
                break;
              case 'malformed':
                reply = const _Reply(
                  body: {
                    'user': {'id': 101},
                  },
                );
                break;
              case 'wrong ID':
                reply = _Reply(
                  body: {
                    'user': {
                      ...h.accountA,
                      'id': 202,
                      'profile_image': expectedImage,
                    },
                  },
                );
                break;
              case 'wrong role':
                reply = _Reply(
                  body: {
                    'user': {
                      ...h.accountA,
                      'role': 'provider',
                      'profile_image': expectedImage,
                    },
                  },
                );
                break;
              case 'unverified':
                reply = _Reply(
                  body: {
                    'user': {
                      ...h.accountA,
                      'is_email_verified': false,
                      'profile_image': expectedImage,
                    },
                  },
                );
                break;
              default:
                reply = _Reply(
                  status: int.parse(kind),
                  body: const {'detail': _private},
                );
            }

            h.imageReplies.add(reply);

            expect(await h.mutate(removal: removal), isFalse);

            expect(h.revision, 1);
            expect(identical(h.session.currentUser, userBefore), isTrue);
            expect(h.session.profileImageError, isNotNull);
            expect(h.session.isUpdatingProfileImage, isFalse);
            expect(h.notifications, notifications + 2);
            expect(_authState(h), equals(authBefore));

            _expectCounts(h, image: 1);
          },
        );
      }
    }
  });

  group('Runtime renewal and photo ordering', () {
    for (final metadataChanges in [false, true]) {
      test('${metadataChanges ? 'metadata-only' : 'unchanged-photo'} renewal '
          'does not increment despite new credentials', () async {
        final h = _Harness();
        await h.login();

        final version = h.tokens.version;
        final credentialRevision = h.tokens.activeCredentialSnapshot!.revision;
        final scope = _scope(h);
        final notifications = h.notifications;

        h.renewedIdentityReply = _Reply(
          body: {
            ...h.accountA,
            if (metadataChanges) ...{
              'username': 'updated_fictional_name',
              'email': 'updated@example.test',
              'phone_number': '0000000001',
            },
          },
        );

        await h.renew();

        expect(h.revision, 1);
        expect(h.tokens.version, version);
        expect(
          h.tokens.activeCredentialSnapshot?.revision,
          credentialRevision + 1,
        );
        expect(h.notifications, notifications + 1);
        expect(h.views.last.revision, 1);
        expect(identical(_scope(h), scope), isTrue);
        expect(h.storage.clearCalls, 0);

        if (metadataChanges) {
          expect(h.session.currentUser?.username, 'updated_fictional_name');
          expect(h.session.currentUser?.email, 'updated@example.test');
          expect(h.session.currentUser?.phoneNumber, '0000000001');
        }

        _expectCounts(h, me: 2, refresh: 1);
      });
    }

    for (final scenario in [
      (name: 'different URL', before: _oldImage, after: _remoteImage),
      (name: 'null-to-URL', before: null, after: _remoteImage),
      (name: 'URL-to-null', before: _oldImage, after: null),
    ]) {
      test('${scenario.name} renewal increments once', () async {
        final h = _Harness(image: scenario.before);
        await h.login();

        final notifications = h.notifications;

        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'profile_image': scenario.after},
        );

        await h.renew();

        expect(h.revision, 2);
        expect(h.session.currentUser?.profileImage, scenario.after);
        expect(h.notifications, notifications + 1);
        expect(h.views.last.revision, 2);
        expect(h.views.last.image, scenario.after);

        _expectCounts(h, me: 2, refresh: 1);
      });
    }

    for (final acceptedImage in [_newImage, _oldImage]) {
      test('upload accepted during paused commit is not double-counted '
          'for $acceptedImage', () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        final version = h.tokens.version;
        final credentialRevision = h.tokens.activeCredentialSnapshot!.revision;

        final pending = await _pausedMutation(h, image: acceptedImage);
        final commit = h.gate();

        h.storage.pauseAccessWrite = commit;
        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'profile_image': _remoteImage},
        );

        final renewal = h.renew();
        await commit.reached;

        expect(h.tokens.activeTokens, isNull);
        expect(h.revision, 1);
        _expectGetterPure(h, 1);

        pending.gate.release();
        expect(await pending.result, isTrue);

        expect(h.revision, 2);
        expect(h.session.currentUser?.profileImage, acceptedImage);

        commit.release();
        await renewal;

        expect(h.revision, 2);
        expect(h.session.currentUser?.profileImage, acceptedImage);
        expect(h.tokens.version, version);
        expect(
          h.tokens.activeCredentialSnapshot?.revision,
          credentialRevision + 1,
        );
        expect(h.notifications, notifications + 3);
        expect(h.storage.clearCalls, 0);

        _expectCounts(h, me: 2, refresh: 1, image: 1);
      });
    }

    for (final removal in [false, true]) {
      test('renewal before ${removal ? 'removal' : 'upload'} completion '
          'does not prematurely increment', () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        final pending = await _pausedMutation(h, removal: removal);

        h.renewedIdentityReply = _Reply(
          body: {
            ...h.accountA,
            'username': 'renewed_fictional_name',
            'profile_image': _remoteImage,
          },
        );

        await h.renew();

        expect(h.revision, 1);
        expect(h.session.currentUser?.profileImage, _oldImage);
        expect(h.session.currentUser?.username, 'renewed_fictional_name');

        pending.gate.release();
        expect(await pending.result, isTrue);

        expect(h.revision, 2);
        expect(h.session.currentUser?.profileImage, removal ? null : _newImage);
        expect(h.session.currentUser?.username, 'renewed_fictional_name');
        expect(h.notifications, notifications + 3);

        _expectCounts(h, me: 2, refresh: 1, image: 1);
      });
    }

    test(
      'mutation starting during renewal waits without an early increment',
      () async {
        final h = _Harness();
        await h.login();

        final refresh = h.gate();
        final image = h.gate();

        h.refreshReply = _Reply(
          body: const {'access': _renewedA},
          gate: refresh,
        );
        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'profile_image': _remoteImage},
        );
        h.imageReplies.add(_Reply(body: _imageBody(h), gate: image));

        final renewal = h.renew();
        await refresh.reached;

        final mutation = h.upload();

        expect(h.session.isUpdatingProfileImage, isTrue);
        expect(h.revision, 1);
        expect(h.callsAt(ApiConfig.profileImageEndpoint), isEmpty);

        refresh.release();
        await renewal;
        await image.reached;

        expect(h.revision, 1);
        expect(h.session.currentUser?.profileImage, _oldImage);

        image.release();
        expect(await mutation, isTrue);

        expect(h.revision, 2);
        _expectCounts(h, me: 2, refresh: 1, image: 1);
      },
    );

    for (final failure in [
      const _Reply(status: 400, body: {'detail': _private}),
      const _Reply(failure: DioExceptionType.receiveTimeout),
    ]) {
      test('${failure.failure == null ? 'rejected' : 'uncertain'} overlapping '
          'mutation and preserved-image renewal do not increment', () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        final pending = await _pausedMutation(h, failure: failure);
        final commit = h.gate();

        h.storage.pauseAccessWrite = commit;
        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'profile_image': _remoteImage},
        );

        final renewal = h.renew();
        await commit.reached;

        pending.gate.release();
        expect(await pending.result, isFalse);

        final profileError = h.session.profileImageError;
        expect(profileError, isNotNull);
        expect(h.revision, 1);

        commit.release();
        await renewal;

        expect(h.revision, 1);
        expect(h.session.currentUser?.profileImage, _oldImage);
        expect(identical(h.session.profileImageError, profileError), isTrue);
        expect(h.notifications, notifications + 3);
        expect(h.storage.clearCalls, 0);

        _expectCounts(h, me: 2, refresh: 1, image: 1);
      });
    }

    test(
      'role transitions increment once and never revive previous scopes',
      () async {
        final h = _Harness();
        await h.login();

        final scopes = <ProfileAccountScope>[_scope(h)];
        final version = h.tokens.version;
        final credentialRevision = h.tokens.activeCredentialSnapshot!.revision;

        final roles = ['provider', 'driver', 'admin'];

        for (var index = 0; index < roles.length; index++) {
          final role = roles[index];
          final notifications = h.notifications;

          h.renewedIdentityReply = _Reply(body: {...h.accountA, 'role': role});

          await h.renew();

          expect(h.revision, index + 2);
          expect(h.session.currentUser?.role, role);
          expect(h.session.currentUser?.profileImage, _oldImage);
          expect(h.tokens.version, version);
          expect(
            h.tokens.activeCredentialSnapshot?.revision,
            credentialRevision + index + 1,
          );
          expect(h.notifications, notifications + 1);

          for (final previous in scopes) {
            expect(h.session.isProfileAccountScopeCurrent(previous), isFalse);
          }

          final view = h.views.last;
          expect(view.revision, index + 2);
          expect(view.role, role);
          expect(view.authenticated, isTrue);

          if (role == 'admin') {
            expect(h.session.captureProfileAccountScope(), isNull);
            expect(view.scope, isNull);
            expect(h.session.canMutateProfileImage, isFalse);
          } else {
            final current = _scope(h);

            expect(
              scopes.any((previous) => identical(previous, current)),
              isFalse,
            );
            expect(identical(view.scope, current), isTrue);
            scopes.add(current);
          }
        }

        _expectCounts(h, me: 4, refresh: 3);
      },
    );

    for (final role in ['provider', 'admin']) {
      test(
        'role and image changing together to $role increment only once',
        () async {
          final h = _Harness();
          await h.login();

          final oldScope = _scope(h);
          final pending = await _pausedMutation(h);
          final notifications = h.notifications;

          h.renewedIdentityReply = _Reply(
            body: {...h.accountA, 'role': role, 'profile_image': _remoteImage},
          );

          await h.renew();

          expect(h.revision, 2);
          expect(h.session.currentUser?.role, role);
          expect(h.session.currentUser?.profileImage, _remoteImage);
          expect(h.session.isUpdatingProfileImage, isFalse);
          expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
          expect(h.notifications, notifications + 1);

          final beforeLateImage = _snapshot(h);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(_snapshot(h), equals(beforeLateImage));
          _expectCounts(h, me: 2, refresh: 1, image: 1);
        },
      );
    }

    for (final stage in ['refresh', 'identity']) {
      for (final reply in [
        const _Reply(failure: DioExceptionType.connectionError),
        const _Reply(failure: DioExceptionType.receiveTimeout),
        const _Reply(status: 429),
        const _Reply(status: 500),
        const _Reply(status: 503),
      ]) {
        test('$stage ${reply.failure?.name ?? reply.status} failure '
            'does not increment', () async {
          final h = _Harness();
          await h.login();

          final authBefore = _authState(h);
          final userBefore = h.session.currentUser;
          final notifications = h.notifications;

          if (stage == 'refresh') {
            h.refreshReply = reply;
          } else {
            h.renewedIdentityReply = reply;
          }

          await expectLater(
            h.renew(),
            _apiFailure(reply.failure == null ? reply.status : null),
          );

          expect(h.revision, 1);
          expect(identical(h.session.currentUser, userBefore), isTrue);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.notifications, notifications);
          expect(_authState(h), equals(authBefore));

          _expectCounts(h, me: stage == 'identity' ? 2 : 1, refresh: 1);
        });
      }
    }

    test(
      'confirmed renewal rejection cleans up without incrementing',
      () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        h.refreshReply = const _Reply(status: 401);

        await expectLater(h.renew(), _apiFailure(401));

        expect(h.revision, 1);
        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.currentUser, isNull);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);
        expect(h.storage.clearCalls, 1);
        expect(h.notifications, notifications + 2);

        _expectCounts(h, refresh: 1);
      },
    );
  });

  group('Logout, cleanup and lifecycle boundaries', () {
    test(
      'pending and duplicate Logout do not increment; later Login does',
      () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        final deletion = h.gate();
        final remote = h.gate();

        h.storage.pauseClear = deletion;
        h.logoutReply = _Reply(
          body: const {'message': 'Fictional logout confirmed.'},
          gate: remote,
        );

        final first = h.session.logout();
        final second = h.session.logout();

        expect(identical(first, second), isTrue);

        final firstObserved = h.track(first);
        final secondObserved = h.track(second);

        expect(h.revision, 1);
        expect(h.session.currentUser, isNull);

        await deletion.reached;
        await remote.reached;

        expect(h.session.isLoggingOut, isTrue);
        expect(h.storage.marker, isTrue);
        expect(h.tokens.activeTokens, isNull);
        _expectGetterPure(h, 1);

        final beforeBlockedLogin = _snapshot(h);

        expect(await h.signIn(asB: true), isFalse);
        h.session.showLogin();

        expect(_snapshot(h), equals(beforeBlockedLogin));

        deletion.release();
        remote.release();

        await firstObserved;
        await secondObserved;

        expect(h.revision, 1);
        expect(h.notifications, notifications + 2);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);

        final clearDone = h.storage.events.lastIndexOf('clear:done');
        expect(
          h.storage.events.skip(clearDone + 1),
          containsAllInOrder(['read-access', 'read-refresh']),
        );

        _expectCounts(h, logout: 1);

        await h.login(asB: true);

        expect(h.revision, 2);
        expect(h.session.currentUser?.id, 202);

        _expectCounts(h, login: 2, me: 2, logout: 1);
      },
    );

    for (final verificationFailure in [false, true]) {
      test('${verificationFailure ? 'storageFailure' : 'suppressed'} cleanup '
          'and retry do not increment', () async {
        final h = _Harness();
        await h.login();

        h.storage
          ..leaveRefresh = !verificationFailure
          ..failVerificationAfterClear = verificationFailure;

        await h.logout();

        expect(h.revision, 1);
        expect(
          h.session.status,
          verificationFailure
              ? SessionStatus.storageFailure
              : SessionStatus.suppressed,
        );
        expect(h.session.logoutResult?.localCleanupVerified, isFalse);
        expect(h.session.canRetryLogoutCleanup, isTrue);

        final beforeBlockedLogin = _snapshot(h);

        expect(await h.signIn(asB: true), isFalse);
        h.session.showLogin();

        expect(_snapshot(h), equals(beforeBlockedLogin));

        final version = h.tokens.version;
        final networkCount = h.adapter.calls.length;

        h.storage
          ..leaveRefresh = false
          ..failVerificationAfterClear = false;

        await h.track(h.session.retryLogoutCleanup());

        expect(h.revision, 1);
        expect(h.tokens.version, version);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.storage.clearCalls, 2);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.adapter.calls, hasLength(networkCount));

        _expectCounts(h, logout: 1);
      });
    }

    test(
      'external lifecycle invalidation does not increment or reset',
      () async {
        final h = _Harness();
        await h.login();

        final oldScope = _scope(h);
        final notifications = h.notifications;
        final requestCount = h.adapter.calls.length;

        h.tokens.beginLifecycle();

        expect(h.revision, 1);
        expect(h.session.currentUser, isNull);
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
        expect(h.notifications, notifications + 1);
        expect(h.adapter.calls, hasLength(requestCount));

        _expectGetterPure(h, 1);
      },
    );

    test(
      'disposal does not increment, reset, notify or perform cleanup',
      () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        final events = List<String>.from(h.storage.events);

        h.disposeController();

        expect(h.revision, 1);
        expect(h.notifications, notifications);
        expect(h.storage.events, events);
        expect(h.storage.clearCalls, 0);
        expect(h.session.captureProfileAccountScope(), isNull);

        _expectGetterPure(h, 1);
        _expectCounts(h);
      },
    );
  });

  group('Late results cannot publish into a newer session', () {
    for (final kind in ['Login response', 'Login identity', 'restoration']) {
      for (final asB in [false, true]) {
        test('late $kind cannot increment after '
            '${asB ? 'Account B Login' : 'fresh Account A Login'}', () async {
          final h = _Harness();
          final gate = h.gate();

          Future<bool>? oldLogin;
          Future<void>? oldRestoration;

          if (kind == 'Login response') {
            h.loginReply = _Reply(
              body: {
                'access': _accessA,
                'refresh': _refreshA,
                'user': h.accountA,
              },
              gate: gate,
            );
            oldLogin = h.signIn();
          } else {
            h.savedIdentityReply = _Reply(body: h.accountA, gate: gate);

            if (kind == 'restoration') {
              h.seedSavedSession();
              oldRestoration = h.restore();
            } else {
              oldLogin = h.signIn();
            }
          }

          await gate.reached;
          expect(h.revision, 0);

          // This is the existing public transition that supersedes
          // pending Login/restoration and releases the loading guard.
          h.session.showLogin();
          h.loginReply = null;
          h.savedIdentityReply = null;

          await h.login(asB: asB);
          expect(h.revision, 1);

          final beforeLateResult = _snapshot(h);

          gate.release();

          if (oldLogin != null) {
            expect(await oldLogin, isFalse);
          } else {
            await oldRestoration!;
          }

          expect(_snapshot(h), equals(beforeLateResult));

          _expectCounts(
            h,
            login: kind == 'restoration' ? 1 : 2,
            me: kind == 'Login response' ? 1 : 2,
          );
        });
      }
    }

    for (final asB in [false, true]) {
      test('late renewal cannot increment after '
          '${asB ? 'Account B Login' : 'same-account re-login'}', () async {
        final h = _Harness();
        await h.login();

        final identity = h.gate();
        h.renewedIdentityReply = _Reply(
          body: {...h.accountA, 'profile_image': _remoteImage},
          gate: identity,
        );

        final checkedRenewal = expectLater(h.renew(), _obsolete);
        await identity.reached;

        await h.login(asB: asB);
        expect(h.revision, 2);

        final beforeLateRenewal = _snapshot(h);

        identity.release();
        await checkedRenewal;

        expect(_snapshot(h), equals(beforeLateRenewal));
        _expectCounts(h, login: 2, me: 3, refresh: 1);
      });
    }

    for (final removal in [false, true]) {
      for (final asB in [false, true]) {
        test('late ${removal ? 'removal' : 'upload'} cannot increment after '
            '${asB ? 'Account B Login' : 'same-account re-login'}', () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedMutation(h, removal: removal);

          await h.login(asB: asB);
          expect(h.revision, 2);

          final beforeLateImage = _snapshot(h);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(_snapshot(h), equals(beforeLateImage));
          _expectCounts(h, login: 2, me: 2, image: 1);
        });
      }
    }

    test(
      'old image completion cannot clear newer account busy state',
      () async {
        final h = _Harness();
        await h.login();

        expect(h.session.currentUser?.id, 101);
        final old = await _pausedMutation(h);

        await h.login(asB: true);

        expect(h.session.currentUser?.id, 202);
        expect(h.session.currentUser?.role, 'provider');

        final newer = await _pausedMutation(h);

        expect(h.revision, 2);
        expect(h.session.isUpdatingProfileImage, isTrue);

        final beforeOldCompletion = _snapshot(h);

        old.gate.release();
        expect(await old.result, isFalse);

        expect(_snapshot(h), equals(beforeOldCompletion));

        newer.gate.release();
        expect(await newer.result, isTrue);

        expect(h.revision, 3);
        expect(h.session.currentUser?.id, 202);
        expect(h.session.currentUser?.role, 'provider');
        expect(h.session.currentUser?.isEmailVerified, isTrue);
        expect(h.session.currentUser?.profileImage, _newImage);
        expect(h.session.profileImageError, isNull);
        expect(h.session.isUpdatingProfileImage, isFalse);

        _expectCounts(h, login: 2, me: 2, image: 2);
      },
    );

    test(
      'old image completion cannot clear newer account validation error',
      () async {
        final h = _Harness();
        await h.login();

        final old = await _pausedMutation(h);

        await h.login(asB: true);
        expect(await h.upload(bytes: Uint8List(0)), isFalse);
        expect(h.revision, 2);
        expect(h.session.profileImageError, isNotNull);

        final beforeOldCompletion = _snapshot(h);

        old.gate.release();
        expect(await old.result, isFalse);

        expect(_snapshot(h), equals(beforeOldCompletion));
        _expectCounts(h, login: 2, me: 2, image: 1);
      },
    );

    test('image completion after Logout cannot increment', () async {
      final h = _Harness();
      await h.login();

      final pending = await _pausedMutation(h);
      await h.logout();

      expect(h.revision, 1);
      final afterLogout = _snapshot(h);

      pending.gate.release();
      expect(await pending.result, isFalse);

      expect(_snapshot(h), equals(afterLogout));
      _expectCounts(h, image: 1, logout: 1);
    });

    test('renewal completion after Logout cannot increment', () async {
      final h = _Harness();
      await h.login();

      final identity = h.gate();
      h.renewedIdentityReply = _Reply(
        body: {...h.accountA, 'profile_image': _remoteImage},
        gate: identity,
      );

      final checkedRenewal = expectLater(h.renew(), _obsolete);
      await identity.reached;

      await h.logout();
      expect(h.revision, 1);

      final afterLogout = _snapshot(h);

      identity.release();
      await checkedRenewal;

      expect(_snapshot(h), equals(afterLogout));
      _expectCounts(h, me: 2, refresh: 1, logout: 1);
    });

    for (final renewal in [false, true]) {
      test('password reset prevents late ${renewal ? 'renewal' : 'image'} '
          'publication increments', () async {
        final h = _Harness();
        await h.login();

        late final _Gate gate;
        Future<bool>? mutation;
        Future<void>? checkedRenewal;

        if (renewal) {
          gate = h.gate();
          h.renewedIdentityReply = _Reply(
            body: {...h.accountA, 'profile_image': _remoteImage},
            gate: gate,
          );

          checkedRenewal = expectLater(h.renew(), _obsolete);
          await gate.reached;
        } else {
          final pending = await _pausedMutation(h);
          gate = pending.gate;
          mutation = pending.result;
        }

        final reset = await h.track(
          h.auth.confirmPasswordReset(
            uid: 'fictional-reset-uid',
            token: 'fictional-reset-label',
            newPassword: 'fictional-reset-input',
            newPasswordConfirm: 'fictional-reset-input',
          ),
        );

        expect(reset.localTokensCleared, isTrue);
        expect(h.revision, 1);
        expect(h.session.currentUser, isNull);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);

        final afterReset = _snapshot(h);

        gate.release();

        if (renewal) {
          await checkedRenewal!;
        } else {
          expect(await mutation!, isFalse);
        }

        expect(_snapshot(h), equals(afterReset));

        _expectCounts(
          h,
          me: renewal ? 2 : 1,
          refresh: renewal ? 1 : 0,
          image: renewal ? 0 : 1,
          reset: 1,
        );
      });
    }

    for (final renewal in [false, true]) {
      test(
        'disposal blocks late ${renewal ? 'renewal' : 'image'} increments',
        () async {
          final h = _Harness();
          await h.login();

          late final _Gate gate;
          Future<bool>? mutation;
          Future<void>? checkedRenewal;

          if (renewal) {
            gate = h.gate();
            h.renewedIdentityReply = _Reply(
              body: {...h.accountA, 'profile_image': _remoteImage},
              gate: gate,
            );
            checkedRenewal = expectLater(h.renew(), _obsolete);
            await gate.reached;
          } else {
            final pending = await _pausedMutation(h);
            gate = pending.gate;
            mutation = pending.result;
          }

          final notifications = h.notifications;

          h.disposeController();
          expect(h.revision, 1);

          gate.release();

          if (renewal) {
            await checkedRenewal!;
          } else {
            expect(await mutation!, isFalse);
          }

          expect(h.revision, 1);
          expect(h.notifications, notifications);
          expect(h.session.captureProfileAccountScope(), isNull);
          expect(h.storage.clearCalls, 0);

          // Disposal is not Logout. AuthService/native work already underway
          // may finish; this test does not falsely require token deletion.
          _expectCounts(
            h,
            me: renewal ? 2 : 1,
            refresh: renewal ? 1 : 0,
            image: renewal ? 0 : 1,
          );
        },
      );
    }
  });

  group('Notification reentrancy', () {
    test(
      'Login acceptance listener sees account, scope and revision together',
      () async {
        final h = _Harness();
        int? observedRevision;
        int? observedUserId;
        ProfileAccountScope? observedScope;
        var observations = 0;

        void listener() {
          if (h.session.isAuthenticated && !h.session.isLoading) {
            observations++;
            observedRevision = h.revision;
            observedUserId = h.session.currentUser?.id;
            observedScope = h.session.captureProfileAccountScope();
          }
        }

        h.session.addListener(listener);
        await h.login();
        h.session.removeListener(listener);

        expect(observations, 1);
        expect(observedRevision, 1);
        expect(observedUserId, 101);
        expect(identical(observedScope, _scope(h)), isTrue);
        expect(h.notifications, 2);

        _expectCounts(h);
      },
    );

    test('Logout from mutation start prevents acceptance increment', () async {
      final h = _Harness();
      await h.login();

      final notifications = h.notifications;
      Future<void>? logout;
      var started = false;
      int? observedStartRevision;

      void listener() {
        if (!started && h.session.isUpdatingProfileImage) {
          started = true;
          observedStartRevision = h.revision;
          logout = h.logout();
        }
      }

      h.session.addListener(listener);

      expect(await h.upload(), isFalse);
      expect(logout, isNotNull);
      await logout!;

      h.session.removeListener(listener);

      expect(observedStartRevision, 1);
      expect(h.revision, 1);
      expect(h.session.currentUser, isNull);
      expect(h.session.logoutResult?.localCleanupVerified, isTrue);
      expect(h.notifications, notifications + 3);

      _expectCounts(h, logout: 1);
    });

    test(
      'Logout after accepted mutation does not roll back its increment',
      () async {
        final h = _Harness();
        await h.login();

        final notifications = h.notifications;
        Future<void>? logout;
        var started = false;
        int? observedAcceptedRevision;
        String? observedAcceptedImage;

        void listener() {
          if (!started &&
              h.session.isAuthenticated &&
              !h.session.isUpdatingProfileImage &&
              h.session.currentUser?.profileImage == _newImage) {
            started = true;
            observedAcceptedRevision = h.revision;
            observedAcceptedImage = h.session.currentUser?.profileImage;
            logout = h.logout();
          }
        }

        h.session.addListener(listener);

        // Existing public behavior: publication happened, but notification
        // initiated Logout, so the final session-liveness check returns false.
        expect(await h.upload(), isFalse);
        expect(logout, isNotNull);
        await logout!;

        h.session.removeListener(listener);

        expect(observedAcceptedRevision, 2);
        expect(observedAcceptedImage, _newImage);
        expect(h.revision, 2);
        expect(h.session.currentUser, isNull);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.notifications, notifications + 4);

        _expectCounts(h, image: 1, logout: 1);
      },
    );

    test(
      'accepted Login followed by listener Logout retains one publication',
      () async {
        final h = _Harness();
        Future<void>? logout;
        var started = false;
        int? observedRevision;

        void listener() {
          if (!started && h.session.isAuthenticated && !h.session.isLoading) {
            started = true;
            observedRevision = h.revision;
            logout = h.logout();
          }
        }

        h.session.addListener(listener);

        expect(await h.signIn(), isTrue);
        expect(logout, isNotNull);
        await logout!;

        h.session.removeListener(listener);

        expect(observedRevision, 1);
        expect(h.revision, 1);
        expect(h.session.currentUser, isNull);
        expect(h.notifications, 4);

        _expectCounts(h, logout: 1);
      },
    );

    test(
      'acceptance listener new Login counts each publication only once',
      () async {
        final h = _Harness();
        Future<bool>? newerLogin;
        var started = false;
        int? observedFirstRevision;

        void listener() {
          if (!started && h.session.isAuthenticated && !h.session.isLoading) {
            started = true;
            observedFirstRevision = h.revision;
            newerLogin = h.signIn(asB: true);
          }
        }

        h.session.addListener(listener);

        expect(await h.signIn(), isTrue);
        expect(newerLogin, isNotNull);
        expect(await newerLogin!, isTrue);

        h.session.removeListener(listener);

        expect(observedFirstRevision, 1);
        expect(h.revision, 2);
        expect(h.session.currentUser?.id, 202);
        expect(h.notifications, 5);

        _expectCounts(h, login: 2, me: 2);
      },
    );
  });
}
