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
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Fictional labels only. These are not JWTs or real credentials.
const _accessA = 'reload-fixture-access-a';
const _refreshA = 'reload-fixture-refresh-a';
const _renewedA = 'reload-fixture-renewed-a';
const _accessB = 'reload-fixture-access-b';
const _refreshB = 'reload-fixture-refresh-b';
const _private = 'fictional-private-reload-diagnostic';

const _oldImage = '/media/profile_images/reload_old.png';
const _newImage = '/media/profile_images/reload_new.png';
const _remoteImage = '/media/profile_images/reload_remote.png';

const _limit = Duration(seconds: 5);

const _sensitive = [
  _accessA,
  _refreshA,
  _renewedA,
  _accessB,
  _refreshB,
  _private,
];

Map<String, dynamic> _account({int id = 101, String role = 'driver'}) {
  return {
    'id': id,
    'username': 'fictional_reload_user_$id',
    'email': 'reload$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': _oldImage,
  };
}

Map<String, dynamic> _userData(UserModel user) {
  return {
    'id': user.id,
    'username': user.username,
    'email': user.email,
    'role': user.role,
    'phone_number': user.phoneNumber,
    'is_email_verified': user.isEmailVerified,
    'profile_image': user.profileImage,
  };
}

void _expectUser(UserModel? actual, Map<String, dynamic> expected) {
  expect(actual, isNotNull);
  expect(_userData(actual!), expected);
}

void _expectSafeText(String text) {
  for (final label in _sensitive) {
    expect(text, isNot(contains(label)));
  }
}

void _expectReloadError(_Harness h, {int? status, bool superseded = false}) {
  final error = h.session.profileReloadError;

  expect(error, isNotNull);
  expect(error!.statusCode, status);
  expect(error.fieldErrors, isEmpty);
  _expectSafeText(error.userMessage);
  _expectSafeText(error.toString());

  if (superseded) {
    expect(error.userMessage, contains('changed while refreshing'));
  }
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

  bool leaveRefresh = false;
  bool failVerificationAfterClear = false;
  bool failNextAccessWrite = false;

  _Gate? pauseAccessWrite;
  _Gate? pauseClear;

  int clearCalls = 0;
  final events = <String>[];

  void _checkRead() {
    if (failVerificationAfterClear && clearCalls > 0) {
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

class _Reply {
  const _Reply({
    this.status = 200,
    this.body,
    this.failure,
    this.cause,
    this.gate,
    this.expectedAccess,
  });

  final int status;
  final Object? body;
  final DioExceptionType? failure;

  // Controlled cause for exercising ApiClient's existing typed-error
  // unwrapping. No production fields or methods are replaced.
  final Object? cause;

  final _Gate? gate;
  final String? expectedAccess;
}

class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      uri = options.uri,
      data = options.data is Map
          ? Map<Object?, Object?>.from(options.data as Map)
          : options.data,
      headers = Map<String, dynamic>.from(options.headers);

  final String method;
  final Uri uri;
  final Object? data;
  final Map<String, dynamic> headers;

  String get path => uri.path;

  List<String> get authorizationValues {
    return headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();
  }

  String? get authorization {
    final values = authorizationValues;
    return values.length == 1 ? values.single : null;
  }

  String get summary => '$method $path';
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final Future<ResponseBody> Function(RequestOptions, _Call) respond;
  final calls = <_Call>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final call = _Call(options);
    calls.add(call);

    if (requestStream != null) {
      await for (final _ in requestStream) {
        // Drain multipart bodies without filesystem or network access.
      }
    }

    return respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

typedef _View = ({
  UserModel? user,
  ProfileAccountScope? scope,
  int revision,
  bool reloadBusy,
  bool imageBusy,
  bool globalLoading,
  ApiException? reloadError,
});

class _Harness {
  _Harness({String role = 'driver', bool enableRenewal = true})
    : accountA = _account(role: role),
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
      views.add((
        user: session.currentUser,
        scope: session.captureProfileAccountScope(),
        revision: session.acceptedProfilePhotoRevision,
        reloadBusy: session.isReloadingProfile,
        imageBusy: session.isUpdatingProfileImage,
        globalLoading: session.isLoading,
        reloadError: session.profileReloadError,
      ));
    });

    if (enableRenewal) {
      api.setRuntimeRenewalCallback(({required int version}) {
        runtimeCallbacks++;
        return session.renewAuthenticatedSession(version: version);
      });
    }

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

  final meReplies = <_Reply>[];
  final imageReplies = <_Reply>[];
  _Reply? refreshReply;

  int notifications = 0;
  int runtimeCallbacks = 0;
  final views = <_View>[];
  final unexpectedRequests = <String>[];

  final _gates = <_Gate>[];
  final _settled = <Future<void>>[];

  bool _closed = false;
  bool _controllerDisposed = false;

  SessionTokenCoordinator get tokens => api.sessionTokens;
  int get revision => session.acceptedProfilePhotoRevision;

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);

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

    _settled.addAll([originalObserved, guardedObserved]);
    return guarded;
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
    expect(session.currentUser?.id, asB ? 202 : 101);
    expect(session.isAuthenticated, isTrue);
  }

  Future<bool> reload(ProfileAccountScope scope) {
    return track(session.reloadProfile(scope: scope));
  }

  Future<void> renew() {
    return track(session.renewAuthenticatedSession(version: tokens.version));
  }

  Future<void> logout() => track(session.logout());

  Future<bool> upload({Uint8List? bytes}) {
    return track(
      session.uploadProfileImage(
        bytes: bytes ?? Uint8List.fromList(utf8.encode('fictional-image')),
        fileName: 'fictional_reload.png',
      ),
    );
  }

  Future<bool> remove() => track(session.removeProfileImage());

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  void _require(bool condition, String message) {
    if (!condition) {
      unexpectedRequests.add(message);
      throw StateError(message);
    }
  }

  Map<String, dynamic> _accountForAccess(String? authorization) {
    final expectedId = authorization == 'Bearer $_accessB' ? 202 : 101;
    final accepted = session.currentUser;

    // Never borrow Account B's data for an Account A credential.
    if (accepted != null && accepted.id == expectedId) {
      return _userData(accepted);
    }

    return Map<String, dynamic>.from(expectedId == 202 ? accountB : accountA);
  }

  Future<ResponseBody> _apply(RequestOptions options, _Reply reply) async {
    // Snapshot response identity and data BEFORE the barrier.
    final encoded = jsonEncode(reply.body);

    if (reply.gate != null) {
      await reply.gate!.pause();
    }

    if (reply.cause != null || reply.failure != null) {
      throw DioException(
        requestOptions: options,
        type: reply.failure ?? DioExceptionType.unknown,
        error: reply.cause,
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

  Future<ResponseBody> _respond(RequestOptions options, _Call call) async {
    final base = Uri.parse(ApiConfig.baseUrl);

    _require(
      call.uri.scheme == base.scheme &&
          call.uri.host == base.host &&
          call.uri.port == base.port,
      'Unexpected HTTP destination.',
    );
    _require(call.uri.query.isEmpty, 'Unexpected query parameters.');
    _require(!options.followRedirects, 'Redirects must remain disabled.');

    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      _require(
        call.authorizationValues.isEmpty,
        'Public Login carried Authorization.',
      );

      final data = call.data;
      _require(data is Map, 'Unexpected Login body.');

      final email = (data as Map)['email'];
      _require(
        email == accountA['email'] || email == accountB['email'],
        'Unexpected fictional Login account.',
      );

      final asB = email == accountB['email'];

      return _apply(
        options,
        _Reply(
          body: {
            'access': asB ? _accessB : _accessA,
            'refresh': asB ? _refreshB : _refreshA,
            'user': asB ? accountB : accountA,
          },
        ),
      );
    }

    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      _require(
        call.authorizationValues.isEmpty,
        'Public refresh carried Authorization.',
      );

      final data = call.data;
      _require(data is Map, 'Unexpected refresh body.');
      _require(
        (data as Map)['refresh'] == _refreshA,
        'Unconfigured fictional refresh identity.',
      );

      return _apply(
        options,
        refreshReply ?? const _Reply(body: {'access': _renewedA}),
      );
    }

    if (call.method == 'POST' &&
        call.path == ApiConfig.passwordResetConfirmEndpoint) {
      _require(
        call.authorizationValues.isEmpty,
        'Public password reset carried Authorization.',
      );

      return _apply(
        options,
        const _Reply(body: {'message': 'Fictional password reset confirmed.'}),
      );
    }

    final authorization = call.authorization;

    _require(
      call.authorizationValues.length == 1 &&
          (authorization == 'Bearer $_accessA' ||
              authorization == 'Bearer $_renewedA' ||
              authorization == 'Bearer $_accessB'),
      'Unexpected protected-request Authorization.',
    );

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      _require(call.data == null, 'Account GET carried a request body.');

      final reply = meReplies.isNotEmpty
          ? meReplies.removeAt(0)
          : _Reply(body: _accountForAccess(authorization));

      if (reply.expectedAccess != null) {
        _require(
          authorization == 'Bearer ${reply.expectedAccess}',
          'Account response used an unexpected credential.',
        );
      }

      return _apply(options, reply);
    }

    if ((call.method == 'PATCH' || call.method == 'DELETE') &&
        call.path == ApiConfig.profileImageEndpoint) {
      final reply = imageReplies.isNotEmpty
          ? imageReplies.removeAt(0)
          : _Reply(
              body: {
                'user': {
                  ..._accountForAccess(authorization),
                  'profile_image': call.method == 'DELETE' ? null : _newImage,
                },
              },
            );

      if (reply.expectedAccess != null) {
        _require(
          authorization == 'Bearer ${reply.expectedAccess}',
          'Image response used an unexpected credential.',
        );
      }

      return _apply(options, reply);
    }

    if (call.method == 'POST' && call.path == ApiConfig.logoutEndpoint) {
      final data = call.data;
      _require(data is Map, 'Unexpected Logout body.');

      _require(
        (data as Map)['refresh'] ==
            (authorization == 'Bearer $_accessB' ? _refreshB : _refreshA),
        'Logout access/refresh account mismatch.',
      );

      return _apply(
        options,
        const _Reply(body: {'message': 'Fictional Logout confirmed.'}),
      );
    }

    unexpectedRequests.add(call.summary);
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

      while (drained < _settled.length) {
        final batch = _settled.sublist(drained);
        drained = _settled.length;
        await Future.wait<void>(batch).timeout(_limit);
      }

      expect(unexpectedRequests, isEmpty);
      expect(meReplies, isEmpty);
      expect(imageReplies, isEmpty);
    } finally {
      disposeController();
      tokens.dispose();
      dio.close(force: true);
    }
  }
}

ProfileAccountScope _scope(_Harness h) {
  final scope = h.session.captureProfileAccountScope();
  expect(scope, isNotNull);
  expect(h.session.isProfileAccountScopeCurrent(scope), isTrue);
  return scope!;
}

Map<String, dynamic> _updated(_Harness h, {String? image = _newImage}) {
  final user = h.session.currentUser!;

  return {
    ..._userData(user),
    'username': 'refreshed_${user.id}',
    'email': 'refreshed${user.id}@example.test',
    'phone_number': '0000000001',
    'profile_image': image,
  };
}

Map<String, Object?> _authState(_Harness h) {
  return {
    'version': h.tokens.version,
    'credentialRevision': h.tokens.activeCredentialSnapshot?.revision,
    'pair': h.tokens.activeTokens,
    'access': h.storage.access,
    'refresh': h.storage.refresh,
    'marker': h.storage.marker,
    'clearCalls': h.storage.clearCalls,
    'storageEvents': List<String>.from(h.storage.events),
  };
}

Map<String, Object?> _snapshot(_Harness h) {
  return {
    ..._authState(h),
    'user': h.session.currentUser,
    'status': h.session.status,
    'globalLoading': h.session.isLoading,
    'globalError': h.session.errorMessage,
    'scope': h.session.captureProfileAccountScope(),
    'photoRevision': h.revision,
    'reloadBusy': h.session.isReloadingProfile,
    'canReload': h.session.canReloadProfile,
    'reloadError': h.session.profileReloadError,
    'imageBusy': h.session.isUpdatingProfileImage,
    'imageError': h.session.profileImageError,
    'logoutResult': h.session.logoutResult,
    'notifications': h.notifications,
    'runtimeCallbacks': h.runtimeCallbacks,
    'requests': h.adapter.calls.map((call) => call.summary).toList(),
  };
}

void _expectPureGetters(_Harness h) {
  final before = _snapshot(h);

  for (var index = 0; index < 20; index++) {
    expect(h.session.canReloadProfile, before['canReload']);
    expect(h.session.isReloadingProfile, before['reloadBusy']);
    expect(h.session.profileReloadError, same(before['reloadError']));
    expect(h.session.acceptedProfilePhotoRevision, before['photoRevision']);
    expect(h.session.captureProfileAccountScope(), same(before['scope']));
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

void _expectVerifiedCleanup(_Harness h) {
  expect(h.storage.access, isNull);
  expect(h.storage.refresh, isNull);

  final index = h.storage.events.lastIndexOf('clear:done');
  expect(index, greaterThanOrEqualTo(0));

  expect(
    h.storage.events.skip(index + 1),
    containsAllInOrder(['read-access', 'read-refresh']),
  );
}

Future<({Future<bool> result, _Gate gate})> _pausedReload(
  _Harness h, {
  Map<String, dynamic>? body,
  int status = 200,
  Object? cause,
}) async {
  final scope = _scope(h);
  final gate = h.gate();

  h.meReplies.add(
    _Reply(
      status: status,
      body: body ?? _updated(h),
      cause: cause,
      gate: gate,
      expectedAccess: h.tokens.activeTokens?.accessToken,
    ),
  );

  final result = h.reload(scope);
  await gate.reached;

  return (result: result, gate: gate);
}

Future<({Future<bool> result, _Gate gate})> _pausedImage(
  _Harness h, {
  bool removal = false,
  _Reply? failure,
}) async {
  final user = h.session.currentUser!;
  final gate = h.gate();

  // Snapshot the accepted account, including Account B and changed roles.
  final body = {
    'user': {..._userData(user), 'profile_image': removal ? null : _newImage},
  };

  h.imageReplies.add(
    _Reply(
      status: failure?.status ?? 200,
      body: failure?.body ?? body,
      failure: failure?.failure,
      cause: failure?.cause,
      gate: gate,
      expectedAccess: h.tokens.activeTokens?.accessToken,
    ),
  );

  final result = removal ? h.remove() : h.upload();
  await gate.reached;

  return (result: result, gate: gate);
}

void main() {
  group('Eligibility and pure state', () {
    test('signed-out controller cannot use a foreign accepted scope', () async {
      final source = _Harness();
      await source.login();
      final foreignScope = _scope(source);

      final h = _Harness();
      final before = _snapshot(h);

      expect(h.session.canReloadProfile, isFalse);
      expect(await h.reload(foreignScope), isFalse);
      _expectPureGetters(h);

      expect(_snapshot(h), equals(before));
      _expectCounts(h, login: 0, me: 0);
    });

    test('Administrator cannot reload using a Driver scope', () async {
      final driver = _Harness();
      await driver.login();

      final h = _Harness(role: 'admin');
      await h.login();

      final before = _snapshot(h);

      expect(h.session.captureProfileAccountScope(), isNull);
      expect(h.session.canReloadProfile, isFalse);
      expect(await h.reload(_scope(driver)), isFalse);
      expect(_snapshot(h), equals(before));

      _expectCounts(h);
    });

    test(
      'unverified Login cannot establish a reload-eligible account',
      () async {
        final driver = _Harness();
        await driver.login();

        final h = _Harness();
        h.accountA['is_email_verified'] = false;

        expect(await h.signIn(), isFalse);
        expect(h.session.captureProfileAccountScope(), isNull);
        expect(h.session.canReloadProfile, isFalse);

        final before = _snapshot(h);
        expect(await h.reload(_scope(driver)), isFalse);
        expect(_snapshot(h), equals(before));

        _expectCounts(h);
      },
    );

    test(
      'foreign-controller scope is rejected despite equal identity values',
      () async {
        final first = _Harness();
        final second = _Harness();

        await first.login();
        await second.login();

        final foreign = _scope(first);
        final current = _scope(second);
        final before = _snapshot(second);

        expect(identical(foreign, current), isFalse);
        expect(await second.reload(foreign), isFalse);
        expect(_snapshot(second), equals(before));

        _expectCounts(second);
      },
    );

    for (final transition in ['Logout', 're-login', 'role change']) {
      test('old scope after $transition cannot start another read', () async {
        final h = _Harness();
        await h.login();

        final old = _scope(h);

        if (transition == 'Logout') {
          await h.logout();
        } else if (transition == 're-login') {
          await h.login();
        } else {
          h.meReplies.add(
            _Reply(
              body: {..._userData(h.session.currentUser!), 'role': 'provider'},
              expectedAccess: _accessA,
            ),
          );
          expect(await h.reload(old), isTrue);
        }

        final before = _snapshot(h);

        expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
        expect(await h.reload(old), isFalse);
        expect(_snapshot(h), equals(before));

        _expectCounts(
          h,
          login: transition == 're-login' ? 2 : 1,
          me: transition == 'Logout' ? 1 : 2,
          logout: transition == 'Logout' ? 1 : 0,
        );
      });
    }
  });

  group('Accepted publication and single flight', () {
    for (final role in ['driver', 'provider']) {
      for (final image in <String?>[_oldImage, _newImage, null]) {
        test('$role coherent reload with image ${image ?? 'null'}', () async {
          final h = _Harness(role: role);
          await h.login();

          final scope = _scope(h);
          final authBefore = _authState(h);
          final notifications = h.notifications;
          final viewStart = h.views.length;
          final body = _updated(h, image: image);

          final pending = await _pausedReload(h, body: body);

          expect(h.session.isReloadingProfile, isTrue);
          expect(h.session.canReloadProfile, isFalse);
          expect(h.session.isLoading, isFalse);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.revision, 1);
          expect(h.notifications, notifications + 1);
          _expectPureGetters(h);

          pending.gate.release();
          expect(await pending.result, isTrue);

          _expectUser(h.session.currentUser, body);
          expect(h.revision, 2);
          expect(identical(_scope(h), scope), isTrue);
          expect(h.session.isReloadingProfile, isFalse);
          expect(h.session.canReloadProfile, isTrue);
          expect(h.session.profileReloadError, isNull);
          expect(h.notifications, notifications + 2);
          expect(_authState(h), equals(authBefore));

          final views = h.views.sublist(viewStart);
          expect(views, hasLength(2));
          expect(views.first.reloadBusy, isTrue);
          expect(views.first.globalLoading, isFalse);
          expect(views.first.revision, 1);
          expect(views.last.reloadBusy, isFalse);
          expect(views.last.globalLoading, isFalse);
          expect(views.last.revision, 2);
          _expectUser(views.last.user, body);
          expect(identical(views.last.scope, scope), isTrue);

          _expectPureGetters(h);
          _expectCounts(h, me: 2);
        });
      }
    }

    test(
      'duplicate and reentrant callers share the identical Future and GET',
      () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);
        final gate = h.gate();
        final notifications = h.notifications;

        h.meReplies.add(
          _Reply(body: _updated(h), gate: gate, expectedAccess: _accessA),
        );

        Future<bool>? reentrant;
        var joined = false;

        void listener() {
          if (!joined && h.session.isReloadingProfile) {
            joined = true;
            reentrant = h.session.reloadProfile(scope: scope);
          }
        }

        h.session.addListener(listener);

        final first = h.session.reloadProfile(scope: scope);
        final second = h.session.reloadProfile(scope: scope);

        expect(identical(first, second), isTrue);
        expect(identical(first, reentrant), isTrue);

        var firstCompletions = 0;
        var secondCompletions = 0;

        final firstObserved = h.track(
          first.then((value) {
            firstCompletions++;
            return value;
          }),
        );

        final secondObserved = h.track(
          second.then((value) {
            secondCompletions++;
            return value;
          }),
        );

        await gate.reached;
        expect(h.callsAt(ApiConfig.meEndpoint), hasLength(2));

        gate.release();

        expect(await firstObserved, isTrue);
        expect(await secondObserved, isTrue);
        expect(await reentrant!, isTrue);

        h.session.removeListener(listener);

        expect(firstCompletions, 1);
        expect(secondCompletions, 1);
        expect(h.revision, 2);
        expect(h.notifications, notifications + 2);

        _expectCounts(h, me: 2);
      },
    );

    test(
      'a settled successful reload permits another explicit reload',
      () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);
        final notifications = h.notifications;

        expect(await h.reload(scope), isTrue);
        expect(await h.reload(scope), isTrue);

        expect(h.revision, 3);
        expect(identical(_scope(h), scope), isTrue);
        expect(h.notifications, notifications + 4);

        _expectCounts(h, me: 3);
      },
    );

    for (final roles in [
      ['driver', 'provider'],
      ['provider', 'driver'],
      ['driver', 'admin'],
      ['provider', 'admin'],
    ]) {
      test('${roles.join(' -> ')} publishes once and returns true', () async {
        final h = _Harness(role: roles.first);
        await h.login();

        final oldScope = _scope(h);
        final authBefore = _authState(h);
        final notifications = h.notifications;
        final body = {..._updated(h), 'role': roles.last};

        h.meReplies.add(_Reply(body: body, expectedAccess: _accessA));

        expect(await h.reload(oldScope), isTrue);

        _expectUser(h.session.currentUser, body);
        expect(h.revision, 2);
        expect(h.notifications, notifications + 2);
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
        expect(_authState(h), equals(authBefore));
        expect(h.views.last.reloadBusy, isFalse);
        expect(h.views.last.revision, 2);

        if (roles.last == 'admin') {
          expect(h.session.captureProfileAccountScope(), isNull);
          expect(h.views.last.scope, isNull);
          expect(h.session.canReloadProfile, isFalse);
        } else {
          final current = _scope(h);
          expect(identical(current, oldScope), isFalse);
          expect(identical(h.views.last.scope, current), isTrue);
        }

        _expectCounts(h, me: 2);
      });
    }

    test(
      'Driver to Provider to Driver to Admin never revives old scopes',
      () async {
        final h = _Harness();
        await h.login();

        final oldScopes = <ProfileAccountScope>[];
        final version = h.tokens.version;
        final roles = ['provider', 'driver', 'admin'];

        for (var index = 0; index < roles.length; index++) {
          final scope = _scope(h);
          oldScopes.add(scope);

          h.meReplies.add(
            _Reply(
              body: {
                ..._userData(h.session.currentUser!),
                'role': roles[index],
              },
              expectedAccess: _accessA,
            ),
          );

          expect(await h.reload(scope), isTrue);
          expect(h.revision, index + 2);
          expect(h.tokens.version, version);

          for (final old in oldScopes) {
            expect(h.session.isProfileAccountScopeCurrent(old), isFalse);
          }
        }

        expect(h.session.currentUser?.role, 'admin');
        expect(h.session.captureProfileAccountScope(), isNull);

        _expectCounts(h, me: 4);
      },
    );

    test(
      'successful owned reload clears prior image and reload errors',
      () async {
        final h = _Harness();
        await h.login();

        expect(await h.upload(bytes: Uint8List(0)), isFalse);
        final imageError = h.session.profileImageError;
        expect(imageError, isNotNull);

        final scope = _scope(h);

        h.meReplies.add(
          const _Reply(
            status: 503,
            body: {'detail': _private},
            expectedAccess: _accessA,
          ),
        );

        expect(await h.reload(scope), isFalse);
        _expectReloadError(h, status: 503);
        expect(identical(h.session.profileImageError, imageError), isTrue);
        expect(h.revision, 1);

        final pending = await _pausedReload(h);

        expect(h.session.profileReloadError, isNull);
        expect(identical(h.session.profileImageError, imageError), isTrue);

        pending.gate.release();
        expect(await pending.result, isTrue);

        expect(h.session.profileReloadError, isNull);
        expect(h.session.profileImageError, isNull);
        expect(h.revision, 2);
        expect(h.notifications, 8);

        _expectCounts(h, me: 3);
      },
    );
  });

  group('Renewal and mutation ordering', () {
    test(
      'reload waits for compatible renewal before dispatching its GET',
      () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);
        final notifications = h.notifications;
        final refresh = h.gate();
        final read = h.gate();

        h.refreshReply = _Reply(
          body: const {'access': _renewedA},
          gate: refresh,
        );

        final renewal = h.renew();
        await refresh.reached;

        final renewed = {
          ..._userData(h.session.currentUser!),
          'profile_image': _remoteImage,
        };
        final reloaded = _updated(h);

        h.meReplies.addAll([
          _Reply(body: renewed, expectedAccess: _renewedA),
          _Reply(body: reloaded, expectedAccess: _renewedA, gate: read),
        ]);

        final reload = h.reload(scope);

        expect(h.session.isReloadingProfile, isTrue);
        expect(h.session.isLoading, isFalse);
        expect(h.callsAt(ApiConfig.meEndpoint), hasLength(1));

        refresh.release();
        await renewal;
        await read.reached;

        expect(h.revision, 2);
        expect(h.session.isReloadingProfile, isTrue);

        read.release();
        expect(await reload, isTrue);

        _expectUser(h.session.currentUser, reloaded);
        expect(h.revision, 3);
        expect(identical(_scope(h), scope), isTrue);
        expect(h.notifications, notifications + 3);

        _expectCounts(h, me: 3, refresh: 1);
      },
    );

    for (final role in ['provider', 'admin']) {
      test(
        'pending role-changing renewal to $role revokes the waiting reload',
        () async {
          final h = _Harness();
          await h.login();

          final scope = _scope(h);
          final refresh = h.gate();

          h.refreshReply = _Reply(
            body: const {'access': _renewedA},
            gate: refresh,
          );

          final renewal = h.renew();
          await refresh.reached;

          h.meReplies.add(
            _Reply(
              body: {..._userData(h.session.currentUser!), 'role': role},
              expectedAccess: _renewedA,
            ),
          );

          final reload = h.reload(scope);

          refresh.release();
          await renewal;

          expect(await reload, isFalse);
          expect(h.session.currentUser?.role, role);
          expect(h.session.isProfileAccountScopeCurrent(scope), isFalse);
          expect(h.session.profileReloadError, isNull);
          expect(h.session.isReloadingProfile, isFalse);
          expect(h.revision, 2);

          _expectCounts(h, me: 2, refresh: 1);
        },
      );
    }

    for (final replayStatus in [200, 401]) {
      test('GET-triggered renewal with replay $replayStatus is conservatively '
          'rejected without another controller read', () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);
        final notifications = h.notifications;

        h.meReplies.addAll([
          const _Reply(status: 401, expectedAccess: _accessA),
          _Reply(
            body: _userData(h.session.currentUser!),
            expectedAccess: _renewedA,
          ),
          _Reply(
            status: replayStatus,
            body: _updated(h),
            expectedAccess: _renewedA,
          ),
        ]);

        expect(await h.reload(scope), isFalse);

        _expectReloadError(h, superseded: true);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.storage.access, _renewedA);
        expect(h.storage.clearCalls, 0);
        expect(h.runtimeCallbacks, 1);
        expect(h.revision, 1);
        expect(h.notifications, notifications + 3);

        final me = h.callsAt(ApiConfig.meEndpoint);
        expect(me.map((call) => call.authorization).toList(), [
          'Bearer $_accessA',
          'Bearer $_accessA',
          'Bearer $_renewedA',
          'Bearer $_renewedA',
        ]);

        _expectCounts(h, me: 4, refresh: 1);

        // Only an explicit subsequent action performs another read.
        expect(await h.reload(scope), isTrue);
        expect(h.revision, 2);
        expect(h.runtimeCallbacks, 1);

        _expectCounts(h, me: 5, refresh: 1);
      });
    }

    test(
      'renewal after GET dispatch prevents its old account publication',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedReload(h);
        final commit = h.gate();

        final renewed = {
          ..._userData(h.session.currentUser!),
          'username': 'newer_renewal_name',
          'profile_image': _remoteImage,
        };

        h.meReplies.add(_Reply(body: renewed, expectedAccess: _renewedA));
        h.storage.pauseAccessWrite = commit;

        final renewal = h.renew();
        await commit.reached;

        expect(h.tokens.activeTokens, isNull);
        expect(h.session.isReloadingProfile, isTrue);

        pending.gate.release();
        commit.release();

        await renewal;
        expect(await pending.result, isFalse);

        _expectUser(h.session.currentUser, renewed);
        _expectReloadError(h, superseded: true);
        expect(h.revision, 2);
        expect(h.storage.clearCalls, 0);

        _expectCounts(h, me: 3, refresh: 1);
      },
    );

    test(
      'late old-credential 401 cannot clear manually renewed credentials',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedReload(h, status: 401);

        h.meReplies.addAll([
          _Reply(
            body: _userData(h.session.currentUser!),
            expectedAccess: _renewedA,
          ),
          const _Reply(status: 401, expectedAccess: _renewedA),
        ]);

        await h.renew();
        final authAfterRenewal = _authState(h);

        pending.gate.release();
        expect(await pending.result, isFalse);

        _expectReloadError(h, superseded: true);
        expect(_authState(h), equals(authAfterRenewal));
        expect(h.storage.clearCalls, 0);
        expect(h.runtimeCallbacks, 0);
        expect(h.session.isAuthenticated, isTrue);

        _expectCounts(h, me: 4, refresh: 1);
      },
    );

    for (final removal in [false, true]) {
      test(
        'accepted ${removal ? 'removal' : 'upload'} invalidates an older GET',
        () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedReload(h);
          final image = await _pausedImage(h, removal: removal);

          image.gate.release();
          expect(await image.result, isTrue);

          final accepted = h.session.currentUser;
          expect(h.revision, 2);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(identical(h.session.currentUser, accepted), isTrue);
          expect(
            h.session.currentUser?.profileImage,
            removal ? null : _newImage,
          );
          expect(h.session.profileImageError, isNull);
          _expectReloadError(h, superseded: true);
          expect(h.revision, 2);

          _expectCounts(h, me: 2, image: 1);
        },
      );

      for (final failure in [
        const _Reply(
          status: 400,
          body: {
            'profile_image': ['Fictional rejected photo.'],
          },
        ),
        const _Reply(failure: DioExceptionType.receiveTimeout),
      ]) {
        test('${removal ? 'removal' : 'upload'} '
            '${failure.failure == null ? 'failure' : 'uncertainty'} '
            'invalidates older GET without replay', () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedReload(h);
          final image = await _pausedImage(
            h,
            removal: removal,
            failure: failure,
          );

          image.gate.release();
          expect(await image.result, isFalse);

          final imageError = h.session.profileImageError;
          expect(imageError, isNotNull);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(h.revision, 1);
          expect(h.session.currentUser?.profileImage, _oldImage);
          expect(identical(h.session.profileImageError, imageError), isTrue);
          _expectReloadError(h, superseded: true);
          expect(h.runtimeCallbacks, 0);
          expect(h.storage.clearCalls, 0);

          _expectCounts(h, me: 2, image: 1);
        });
      }

      test(
        'reload during active ${removal ? 'removal' : 'upload'} is rejected',
        () async {
          final h = _Harness();
          await h.login();

          final scope = _scope(h);
          final image = await _pausedImage(h, removal: removal);
          final before = _snapshot(h);

          expect(h.session.canReloadProfile, isFalse);
          expect(await h.reload(scope), isFalse);
          expect(_snapshot(h), equals(before));

          image.gate.release();
          expect(await image.result, isTrue);

          _expectCounts(h, image: 1);
        },
      );
    }
  });

  group('Errors and guarded recovery', () {
    for (final kind in [
      '403',
      '429',
      '500',
      '503',
      'timeout',
      'connection',
      'missing image',
      'unsupported role',
      'malformed',
    ]) {
      test(
        '$kind preserves accepted account and recoverable credentials',
        () async {
          final h = _Harness();
          await h.login();

          final scope = _scope(h);
          final user = h.session.currentUser;
          final authBefore = _authState(h);
          final notifications = h.notifications;

          late final _Reply reply;
          int? status;

          switch (kind) {
            case 'timeout':
              reply = const _Reply(failure: DioExceptionType.receiveTimeout);
              break;
            case 'connection':
              reply = const _Reply(failure: DioExceptionType.connectionError);
              break;
            case 'missing image':
              final body = _userData(user!)..remove('profile_image');
              body['backend_debug'] = _private;
              reply = _Reply(body: body);
              status = 200;
              break;
            case 'unsupported role':
              reply = _Reply(body: {..._userData(user!), 'role': _private});
              status = 200;
              break;
            case 'malformed':
              reply = const _Reply(
                body: {
                  'user': {'id': 101},
                  'access': _accessA,
                  'refresh': _refreshA,
                  'backend_debug': _private,
                },
              );
              status = 200;
              break;
            default:
              status = int.parse(kind);
              reply = _Reply(
                status: status,
                body: const {
                  'detail': _private,
                  'refresh': [_refreshA],
                },
              );
          }

          h.meReplies.add(reply);

          expect(await h.reload(scope), isFalse);

          expect(identical(h.session.currentUser, user), isTrue);
          expect(h.session.currentUser?.profileImage, _oldImage);
          expect(identical(_scope(h), scope), isTrue);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.session.isLoading, isFalse);
          expect(h.session.isReloadingProfile, isFalse);
          expect(h.revision, 1);
          expect(h.notifications, notifications + 2);
          expect(_authState(h), equals(authBefore));
          _expectReloadError(h, status: status);

          _expectCounts(h, me: 2);
        },
      );
    }

    for (final kind in ['wrong ID', 'unverified', 'attributable 401']) {
      test(
        '$kind hides authentication before verified cleanup completes',
        () async {
          final h = _Harness(enableRenewal: kind != 'attributable 401');
          await h.login();

          final scope = _scope(h);
          final deletion = h.gate();
          final notifications = h.notifications;
          h.storage.pauseClear = deletion;

          final body = kind == 'wrong ID'
              ? Map<String, dynamic>.from(h.accountB)
              : {
                  ..._userData(h.session.currentUser!),
                  'is_email_verified': false,
                };

          h.meReplies.add(
            _Reply(
              status: kind == 'attributable 401' ? 401 : 200,
              body: body,
              expectedAccess: _accessA,
            ),
          );

          final result = h.reload(scope);
          await deletion.reached;

          expect(h.session.currentUser, isNull);
          expect(h.session.isAuthenticated, isFalse);
          expect(h.session.isLoading, isTrue);
          expect(h.session.status, SessionStatus.checking);
          expect(h.session.isReloadingProfile, isFalse);
          expect(h.session.isProfileAccountScopeCurrent(scope), isFalse);
          expect(h.tokens.activeTokens, isNull);
          expect(h.storage.marker, isTrue);
          expect(h.storage.access, _accessA);
          expect(h.storage.refresh, _refreshA);
          expect(h.storage.clearCalls, 1);
          expect(h.revision, 1);

          deletion.release();
          expect(await result, isFalse);

          expect(h.session.status, SessionStatus.signedOut);
          expect(h.session.isLoading, isFalse);
          expect(h.notifications, notifications + 3);
          expect(h.runtimeCallbacks, 0);
          _expectVerifiedCleanup(h);
          _expectSafeText(h.session.errorMessage ?? '');

          expect(await h.reload(scope), isFalse);
          _expectCounts(h, me: 2);
        },
      );
    }

    test('refresh rejection owns recovery without a second cleanup', () async {
      final h = _Harness();
      await h.login();

      final scope = _scope(h);

      h.meReplies.add(const _Reply(status: 401, expectedAccess: _accessA));
      h.refreshReply = const _Reply(status: 401);

      expect(await h.reload(scope), isFalse);

      expect(h.runtimeCallbacks, 1);
      expect(h.storage.clearCalls, 1);
      expect(h.session.status, SessionStatus.signedOut);
      expect(h.session.profileReloadError, isNull);
      expect(h.revision, 1);
      _expectVerifiedCleanup(h);

      _expectCounts(h, me: 2, refresh: 1);
    });

    test(
      'typed storage failure uses suppression without deleting tokens',
      () async {
        final h = _Harness();
        await h.login();

        h.meReplies.add(
          const _Reply(
            cause: SessionStorageException(),
            expectedAccess: _accessA,
          ),
        );

        expect(await h.reload(_scope(h)), isFalse);

        expect(h.session.status, SessionStatus.storageFailure);
        expect(h.session.currentUser, isNull);
        expect(h.session.captureProfileAccountScope(), isNull);
        expect(h.tokens.activeTokens, isNull);
        expect(h.storage.marker, isTrue);
        expect(h.storage.access, _accessA);
        expect(h.storage.refresh, _refreshA);
        expect(h.storage.clearCalls, 0);
        expect(h.revision, 1);

        _expectCounts(h, me: 2);
      },
    );

    test(
      'typed obsolete failure is a safe read failure, not cleanup',
      () async {
        final h = _Harness();
        await h.login();

        final authBefore = _authState(h);
        final user = h.session.currentUser;

        h.meReplies.add(
          const _Reply(
            cause: ObsoleteSessionOperation(),
            expectedAccess: _accessA,
          ),
        );

        expect(await h.reload(_scope(h)), isFalse);

        expect(_authState(h), equals(authBefore));
        expect(identical(h.session.currentUser, user), isTrue);
        _expectReloadError(h, superseded: true);

        _expectCounts(h, me: 2);
      },
    );

    for (final storageFailure in [false, true]) {
      test('${storageFailure ? 'unverifiable' : 'partial'} rejection cleanup '
          'does not falsely claim success', () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);

        h.storage
          ..leaveRefresh = !storageFailure
          ..failVerificationAfterClear = storageFailure;

        h.meReplies.add(_Reply(body: h.accountB, expectedAccess: _accessA));

        expect(await h.reload(scope), isFalse);

        expect(
          h.session.status,
          storageFailure
              ? SessionStatus.storageFailure
              : SessionStatus.suppressed,
        );
        expect(h.session.currentUser, isNull);
        expect(h.session.canReloadProfile, isFalse);
        expect(h.session.isLoading, isFalse);
        expect(h.storage.clearCalls, 1);
        expect(h.revision, 1);

        final before = _snapshot(h);
        expect(await h.reload(scope), isFalse);
        expect(_snapshot(h), equals(before));

        _expectCounts(h, me: 2);
      });
    }
  });

  group('Lifecycle isolation and cleanup ownership', () {
    for (final asB in [false, true]) {
      for (final lateKind in ['success', '401', 'storage error']) {
        test('late $lateKind cannot affect '
            '${asB ? 'Account B' : 'fresh Account A'}', () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedReload(
            h,
            status: lateKind == '401' ? 401 : 200,
            cause: lateKind == 'storage error'
                ? const SessionStorageException()
                : null,
          );

          await h.login(asB: asB);

          final beforeLateResult = _snapshot(h);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(_snapshot(h), equals(beforeLateResult));
          expect(h.session.currentUser?.id, asB ? 202 : 101);
          expect(h.revision, 2);
          expect(h.storage.clearCalls, 0);

          _expectCounts(h, login: 2, me: 3);
        });
      }
    }

    test(
      'old completion cannot clear Account B newer reload busy state',
      () async {
        final h = _Harness();
        await h.login();

        final old = await _pausedReload(h);
        await h.login(asB: true);
        final newer = await _pausedReload(h);

        expect(h.session.currentUser?.id, 202);
        expect(h.session.isReloadingProfile, isTrue);

        final beforeOldCompletion = _snapshot(h);

        old.gate.release();
        expect(await old.result, isFalse);

        expect(_snapshot(h), equals(beforeOldCompletion));

        newer.gate.release();
        expect(await newer.result, isTrue);

        expect(h.session.currentUser?.id, 202);
        expect(h.session.currentUser?.role, 'provider');
        expect(h.revision, 3);
        expect(h.session.profileReloadError, isNull);

        _expectCounts(h, login: 2, me: 4);
      },
    );

    test('old completion cannot clear Account B newer reload error', () async {
      final h = _Harness();
      await h.login();

      final old = await _pausedReload(h);
      await h.login(asB: true);

      h.meReplies.add(
        const _Reply(
          status: 503,
          body: {'detail': _private},
          expectedAccess: _accessB,
        ),
      );

      expect(await h.reload(_scope(h)), isFalse);
      _expectReloadError(h, status: 503);

      final beforeOldCompletion = _snapshot(h);

      old.gate.release();
      expect(await old.result, isFalse);

      expect(_snapshot(h), equals(beforeOldCompletion));

      _expectCounts(h, login: 2, me: 4);
    });

    test(
      'Logout remains available and old GET cannot compete with cleanup',
      () async {
        final h = _Harness();
        await h.login();

        final scope = _scope(h);
        final pending = await _pausedReload(h);
        final deletion = h.gate();
        h.storage.pauseClear = deletion;

        final logout = h.logout();
        await deletion.reached;

        expect(h.session.currentUser, isNull);
        expect(h.session.isLoggingOut, isTrue);
        expect(h.session.isReloadingProfile, isFalse);
        expect(h.storage.clearCalls, 1);

        final beforeOldRead = _snapshot(h);

        pending.gate.release();
        expect(await pending.result, isFalse);

        expect(_snapshot(h), equals(beforeOldRead));
        expect(await h.reload(scope), isFalse);
        expect(h.storage.clearCalls, 1);

        deletion.release();
        await logout;

        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.storage.clearCalls, 1);
        expect(h.revision, 1);
        _expectVerifiedCleanup(h);

        _expectCounts(h, me: 2, logout: 1);
      },
    );

    for (final storageFailure in [false, true]) {
      test(
        'reload cannot bypass prior '
        '${storageFailure ? 'storageFailure' : 'suppressed'} Logout cleanup',
        () async {
          final h = _Harness();
          await h.login();

          final scope = _scope(h);

          h.storage
            ..leaveRefresh = !storageFailure
            ..failVerificationAfterClear = storageFailure;

          await h.logout();

          expect(h.session.canRetryLogoutCleanup, isTrue);
          expect(h.session.canReloadProfile, isFalse);

          final before = _snapshot(h);

          expect(await h.reload(scope), isFalse);
          expect(await h.signIn(asB: true), isFalse);
          h.session.showLogin();

          expect(_snapshot(h), equals(before));

          h.storage
            ..leaveRefresh = false
            ..failVerificationAfterClear = false;

          await h.track(h.session.retryLogoutCleanup());

          expect(h.session.logoutResult?.localCleanupVerified, isTrue);
          expect(h.storage.clearCalls, 2);
          expect(h.revision, 1);

          _expectCounts(h, logout: 1);
        },
      );
    }

    for (final transition in [
      'password reset',
      'external invalidation',
      'dispose',
    ]) {
      test('$transition prevents pending reload publication', () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedReload(h);

        if (transition == 'password reset') {
          final reset = await h.track(
            h.auth.confirmPasswordReset(
              uid: 'fictional-reset-uid',
              token: 'fictional-reset-label',
              newPassword: 'fictional-reset-input',
              newPasswordConfirm: 'fictional-reset-input',
            ),
          );
          expect(reset.localTokensCleared, isTrue);
        } else if (transition == 'external invalidation') {
          h.tokens.beginLifecycle();
        } else {
          h.disposeController();
        }

        final beforeLateResult = _snapshot(h);

        pending.gate.release();
        expect(await pending.result, isFalse);

        expect(_snapshot(h), equals(beforeLateResult));
        expect(h.session.canReloadProfile, isFalse);
        expect(h.session.isReloadingProfile, isFalse);
        expect(h.revision, 1);

        // Disposal is not Logout and need not delete credentials.
        if (transition == 'dispose') {
          expect(h.storage.clearCalls, 0);
        }

        _expectCounts(h, me: 2, reset: transition == 'password reset' ? 1 : 0);
      });
    }
  });

  group('Synchronous notification reentrancy', () {
    test('start listener Logout prevents account GET dispatch', () async {
      final h = _Harness();
      await h.login();

      final scope = _scope(h);
      final notifications = h.notifications;
      Future<void>? logout;
      var started = false;

      void listener() {
        if (!started && h.session.isReloadingProfile) {
          started = true;
          logout = h.logout();
        }
      }

      h.session.addListener(listener);

      expect(await h.reload(scope), isFalse);
      expect(logout, isNotNull);
      await logout!;

      h.session.removeListener(listener);

      expect(h.revision, 1);
      expect(h.notifications, notifications + 3);
      expect(h.session.logoutResult?.localCleanupVerified, isTrue);

      _expectCounts(h, logout: 1);
    });

    test('start listener Login prevents old account GET dispatch', () async {
      final h = _Harness();
      await h.login();

      final scope = _scope(h);
      final notifications = h.notifications;
      Future<bool>? login;
      var started = false;

      void listener() {
        if (!started && h.session.isReloadingProfile) {
          started = true;
          login = h.signIn(asB: true);
        }
      }

      h.session.addListener(listener);

      expect(await h.reload(scope), isFalse);
      expect(login, isNotNull);
      expect(await login!, isTrue);

      h.session.removeListener(listener);

      expect(h.session.currentUser?.id, 202);
      expect(h.revision, 2);
      expect(h.notifications, notifications + 4);

      _expectCounts(h, login: 2, me: 2);
    });

    for (final action in ['Logout', 'Login']) {
      test(
        'completion listener $action prevents stale success reporting',
        () async {
          final h = _Harness();
          await h.login();

          final scope = _scope(h);
          final notifications = h.notifications;
          final body = {..._updated(h), 'username': 'accepted_reload_name'};

          h.meReplies.add(_Reply(body: body, expectedAccess: _accessA));

          Future<void>? logout;
          Future<bool>? login;
          var started = false;
          int? acceptedRevision;

          void listener() {
            if (!started &&
                !h.session.isReloadingProfile &&
                h.session.currentUser?.username == 'accepted_reload_name') {
              started = true;
              acceptedRevision = h.revision;

              if (action == 'Logout') {
                logout = h.logout();
              } else {
                login = h.signIn(asB: true);
              }
            }
          }

          h.session.addListener(listener);

          expect(await h.reload(scope), isFalse);
          expect(acceptedRevision, 2);

          if (action == 'Logout') {
            expect(logout, isNotNull);
            await logout!;
            expect(h.session.currentUser, isNull);
            expect(h.revision, 2);
            expect(h.notifications, notifications + 4);
          } else {
            expect(login, isNotNull);
            expect(await login!, isTrue);
            expect(h.session.currentUser?.id, 202);
            expect(h.revision, 3);
            expect(h.notifications, notifications + 5);
          }

          h.session.removeListener(listener);

          _expectCounts(
            h,
            login: action == 'Login' ? 2 : 1,
            me: action == 'Login' ? 3 : 2,
            logout: action == 'Logout' ? 1 : 0,
          );
        },
      );
    }

    test('old terminal handler cannot clear a reentrant new reload', () async {
      final h = _Harness();
      await h.login();

      final scope = _scope(h);
      final gate = h.gate();
      final notifications = h.notifications;
      Future<bool>? newer;
      var started = false;

      h.meReplies.add(
        const _Reply(
          status: 503,
          body: {'detail': _private},
          expectedAccess: _accessA,
        ),
      );

      void listener() {
        if (!started &&
            !h.session.isReloadingProfile &&
            h.session.profileReloadError != null) {
          started = true;

          h.meReplies.add(
            _Reply(body: _updated(h), expectedAccess: _accessA, gate: gate),
          );

          newer = h.reload(scope);
        }
      }

      h.session.addListener(listener);

      expect(await h.reload(scope), isFalse);
      expect(newer, isNotNull);
      await gate.reached;

      expect(h.session.isReloadingProfile, isTrue);
      expect(h.session.profileReloadError, isNull);

      gate.release();
      expect(await newer!, isTrue);

      h.session.removeListener(listener);

      expect(h.revision, 2);
      expect(h.notifications, notifications + 4);
      expect(h.session.profileReloadError, isNull);

      _expectCounts(h, me: 3);
    });

    test(
      'reload errors and diagnostic logs do not expose fictional secrets',
      () async {
        final h = _Harness();
        await h.login();

        final previousDebugPrint = debugPrint;
        final lines = <String>[];

        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) {
            lines.add(message);
          }
        };

        try {
          h.meReplies.add(
            const _Reply(
              status: 503,
              body: {
                'detail': _private,
                'refresh': [_refreshA],
                'access': [_accessA],
              },
              expectedAccess: _accessA,
            ),
          );

          expect(await h.reload(_scope(h)), isFalse);
          _expectReloadError(h, status: 503);
        } finally {
          debugPrint = previousDebugPrint;
        }

        _expectSafeText(lines.join('\n'));
        expect(h.storage.clearCalls, 0);

        _expectCounts(h, me: 2);
      },
    );
  });
}
