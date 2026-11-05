import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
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

// Fictional labels only. These are not JWTs.
const _accessA = 'profile-controller-account-a-access';
const _renewedAccessA = 'profile-controller-account-a-renewed-access';
const _refreshA = 'profile-controller-account-a-refresh';
const _accessB = 'profile-controller-account-b-access';
const _refreshB = 'profile-controller-account-b-refresh';

const _oldImage = '/media/profile_images/fictional_old.png';
const _newImage = '/media/profile_images/fictional_new.png';
const _remoteImage = '/media/profile_images/fictional_remote.png';
const _privateMarker = 'fictional-private-backend-marker';

const _limit = Duration(seconds: 5);

Uint8List _bytes() {
  // Not an actual image. Django image-content validation is outside
  // these isolated controller/client tests.
  return Uint8List.fromList(utf8.encode('fictional-image-content'));
}

Map<String, dynamic> _account({
  int id = 1,
  String role = 'driver',
  bool verified = true,
  String? image = _oldImage,
}) {
  return {
    'id': id,
    'username': 'fictional_user_$id',
    'email': 'user$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': verified,
    'profile_image': image,
  };
}

Map<String, dynamic> _userJson(UserModel user) {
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

Map<String, dynamic> _imageBody(_Harness h, {String? image = _newImage}) {
  return {
    'message': 'Fictional profile image result.',
    'user': {..._userJson(h.session.currentUser!), 'profile_image': image},
  };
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

void _expectIdle(_Harness h) {
  expect(h.session.isUpdatingProfileImage, isFalse);
  expect(h.session.isLoading, isFalse);
}

void _expectNoImageDispatch(_Harness h) {
  expect(h.profile.uploadCalls, 0);
  expect(h.profile.removeCalls, 0);
  expect(h.callsAt(ApiConfig.profileImageEndpoint), isEmpty);
}

void _expectNotStarted(_Harness h, {int? status}) {
  final error = h.session.profileImageError;

  expect(error, isNotNull);
  expect(error!.statusCode, status);
  expect(error.userMessage, contains('was not started'));
  expect(error.userMessage, isNot(contains('may already have been saved')));
  expect(error.toString(), isNot(contains(_privateMarker)));
}

void _expectUnconfirmed(_Harness h, {int? status}) {
  final error = h.session.profileImageError;

  expect(error, isNotNull);
  expect(error!.statusCode, status);
  expect(error.userMessage, contains('could not be confirmed'));
  expect(error.userMessage, contains('may already have been saved'));
  expect(error.toString(), isNot(contains(_privateMarker)));
}

void _expectAccountFields(
  UserModel actual,
  Map<String, dynamic> expected, {
  required String? image,
}) {
  expect(actual.id, expected['id']);
  expect(actual.username, expected['username']);
  expect(actual.email, expected['email']);
  expect(actual.role, expected['role']);
  expect(actual.phoneNumber, expected['phone_number']);
  expect(actual.isEmailVerified, expected['is_email_verified']);
  expect(actual.profileImage, image);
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
  bool failReads = false;
  bool failVerificationAfterClear = false;

  int clearCalls = 0;
  _Gate? nextAccessWriteGate;

  final events = <String>[];

  void _checkRead() {
    if (failReads || (failVerificationAfterClear && clearCalls > 0)) {
      throw StateError('Fictional secure-storage read failure.');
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

    final gate = nextAccessWriteGate;
    nextAccessWriteGate = null;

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

    events.add('delete-access');
    access = null;

    events.add('delete-refresh');
    if (!leaveRefresh) {
      refresh = null;
    }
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
}

typedef _Responder = Future<ResponseBody> Function(RequestOptions options);

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final _Responder respond;
  final calls = <_Call>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add(_Call(options));

    // Consume multipart output without accessing the filesystem/network.
    if (requestStream != null) {
      await for (final _ in requestStream) {
        // Drain the request body.
      }
    }

    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

class _ObservedProfileService extends ProfileService {
  _ObservedProfileService(super.apiClient);

  int uploadCalls = 0;
  int removeCalls = 0;

  @override
  Future<UserModel> uploadProfileImage({
    required Uint8List bytes,
    required String fileName,
  }) {
    uploadCalls++;

    return super.uploadProfileImage(bytes: bytes, fileName: fileName);
  }

  @override
  Future<UserModel> removeProfileImage() {
    removeCalls++;
    return super.removeProfileImage();
  }
}

class _FixtureAuthService extends AuthService {
  _FixtureAuthService(super.api, super.storage);

  UserModel? unverifiedLoginFixture;

  @override
  Future<UserModel> login({
    required String email,
    required String password,
    int? sessionVersion,
  }) async {
    final fixture = unverifiedLoginFixture;

    if (fixture == null) {
      return super.login(
        email: email,
        password: password,
        sessionVersion: sessionVersion,
      );
    }

    // Deliberately broken AuthService result for a defensive-boundary test.
    // This does not claim that production /me/ accepts unverified users.
    final version = sessionVersion ?? sessionTokens.beginLifecycle();

    await sessionTokens.commitValidatedSession(
      version,
      SessionTokenPair(
        accessToken: _accessA,
        refreshToken: _refreshA,
        validatedUserId: fixture.id,
      ),
    );

    return fixture;
  }
}

class _AuthSnapshot {
  _AuthSnapshot(_Harness h)
    : version = h.tokens.version,
      revision = h.tokens.activeCredentialSnapshot?.revision,
      pair = h.tokens.activeTokens,
      access = h.storage.access,
      refresh = h.storage.refresh,
      marker = h.storage.marker,
      storageEvents = List<String>.from(h.storage.events),
      nonImageRequests = h.nonImageRequests,
      runtimeCallbacks = h.runtimeCallbacks;

  final int version;
  final int? revision;
  final SessionTokenPair? pair;
  final String? access;
  final String? refresh;
  final bool marker;
  final List<String> storageEvents;
  final int nonImageRequests;
  final int runtimeCallbacks;

  void expectUnchanged(_Harness h) {
    expect(h.tokens.version, version);
    expect(h.tokens.activeCredentialSnapshot?.revision, revision);
    expect(identical(h.tokens.activeTokens, pair), isTrue);
    expect(h.storage.access, access);
    expect(h.storage.refresh, refresh);
    expect(h.storage.marker, marker);
    expect(h.storage.events, storageEvents);
    expect(h.nonImageRequests, nonImageRequests);
    expect(h.runtimeCallbacks, runtimeCallbacks);
  }
}

class _PendingImage {
  const _PendingImage(this.result, this.gate);

  final Future<bool> result;
  final _Gate gate;
}

class _Harness {
  _Harness({String role = 'driver', bool injectProfile = true})
    : accountA = _account(role: role),
      accountB = _account(id: 2, role: 'provider') {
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
    auth = _FixtureAuthService(api, storage);
    profile = _ObservedProfileService(api);

    session = injectProfile
        ? SessionController(auth, profileService: profile)
        : SessionController(auth);

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbacks++;
      return session.renewAuthenticatedSession(version: version);
    });

    addTearDown(close);
  }

  final storage = _MemoryStorage();

  Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;

  late final Dio dio;
  late final _Adapter adapter;
  late final ApiClient api;
  late final _FixtureAuthService auth;
  late final _ObservedProfileService profile;
  late final SessionController session;

  final imageReplies = <_Reply>[];
  final unexpectedRequests = <String>[];
  final _gates = <_Gate>[];
  final _settled = <Future<void>>[];

  _Reply? savedIdentityReply;
  _Reply? refreshReply;
  _Reply? renewedIdentityReply;

  int runtimeCallbacks = 0;
  bool _controllerDisposed = false;

  SessionTokenCoordinator get tokens => api.sessionTokens;

  int get nonImageRequests => adapter.calls
      .where((call) => call.path != ApiConfig.profileImageEndpoint)
      .length;

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  String? _authorizationFor(RequestOptions options) {
    for (final entry in options.headers.entries) {
      if (entry.key.toLowerCase() == 'authorization') {
        return entry.value?.toString();
      }
    }

    return null;
  }

  _Gate gate() {
    final result = _Gate();
    _gates.add(result);
    return result;
  }

  Future<T> track<T>(Future<T> work) {
    final guarded = work.timeout(_limit);

    // Observe failures immediately. Tests still await/assert guarded.
    _settled.add(
      guarded.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );

    return guarded;
  }

  Future<void> login({bool asB = false}) async {
    final account = asB ? accountB : accountA;

    final accepted = await track(
      session.login(
        email: account['email'] as String,
        password: 'fictional-login-input',
      ),
    );

    expect(accepted, isTrue);
    expect(session.isAuthenticated, isTrue);
    expect(session.currentUser?.id, account['id']);
  }

  Future<bool> upload({Uint8List? bytes, String fileName = 'fictional.png'}) {
    return track(
      session.uploadProfileImage(bytes: bytes ?? _bytes(), fileName: fileName),
    );
  }

  Future<bool> remove() => track(session.removeProfileImage());

  Future<void> renew() {
    return track(session.renewAuthenticatedSession(version: tokens.version));
  }

  Future<void> logout() => track(session.logout());

  Future<void> restore() => track(session.restoreSession());

  Future<ResponseBody> _apply(RequestOptions options, _Reply reply) async {
    // Capture response content before pausing, so later fixture changes
    // cannot turn an intentionally old response into a newer one.
    final encodedBody = jsonEncode(reply.body);

    if (reply.gate != null) {
      await reply.gate!.pause();
    }

    if (reply.failure != null) {
      throw DioException(requestOptions: options, type: reply.failure!);
    }

    return ResponseBody.fromString(
      encodedBody,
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
      final isB = data['email'] == accountB['email'];

      return _apply(
        options,
        _Reply(
          body: {
            'access': isB ? _accessB : _accessA,
            'refresh': isB ? _refreshB : _refreshA,
            'user': isB ? accountB : accountA,
          },
        ),
      );
    }

    if (method == 'POST' && path == ApiConfig.tokenRefreshEndpoint) {
      return _apply(
        options,
        refreshReply ?? const _Reply(body: {'access': _renewedAccessA}),
      );
    }

    if (method == 'GET' && path == ApiConfig.meEndpoint) {
      final authorization = _authorizationFor(options);

      if (authorization == 'Bearer $_renewedAccessA') {
        return _apply(options, renewedIdentityReply ?? _Reply(body: accountA));
      }

      if (authorization == 'Bearer $_accessA') {
        return _apply(options, savedIdentityReply ?? _Reply(body: accountA));
      }

      if (authorization == 'Bearer $_accessB') {
        return _apply(options, _Reply(body: accountB));
      }
    }

    if ((method == 'PATCH' || method == 'DELETE') &&
        path == ApiConfig.profileImageEndpoint) {
      final authorization = _authorizationFor(options);

      final Map<String, dynamic> account;

      if (authorization == 'Bearer $_accessB') {
        account = accountB;
      } else if (authorization == 'Bearer $_accessA' ||
          authorization == 'Bearer $_renewedAccessA') {
        account = accountA;
      } else {
        unexpectedRequests.add('$method $path: unexpected authorization');
        throw StateError('Unexpected fictional profile authorization.');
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
    throw StateError('Unexpected isolated-test API request.');
  }

  void disposeController() {
    if (!_controllerDisposed) {
      _controllerDisposed = true;
      session.dispose();
    }
  }

  Future<void> close() async {
    for (final gate in _gates) {
      gate.release();
    }

    try {
      // Drain tracked work, including work started by completion listeners.
      var drained = 0;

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

Future<_PendingImage> _pausedImage(_Harness h, {bool removal = false}) async {
  final gate = h.gate();

  h.imageReplies.add(
    _Reply(
      body: _imageBody(h, image: removal ? null : _newImage),
      gate: gate,
    ),
  );

  final result = removal ? h.remove() : h.upload();
  await gate.reached;

  return _PendingImage(result, gate);
}

void main() {
  group('Profile eligibility and dependency injection', () {
    test(
      'legacy constructor works and missing dependency blocks actions',
      () async {
        final h = _Harness(injectProfile: false);
        await h.login();

        final before = _AuthSnapshot(h);

        expect(h.session.canMutateProfileImage, isFalse);
        expect(await h.upload(), isFalse);
        expect(await h.remove(), isFalse);

        _expectNoImageDispatch(h);
        before.expectUnchanged(h);
      },
    );

    test('signed-out account cannot dispatch image actions', () async {
      final h = _Harness();

      expect(h.session.canMutateProfileImage, isFalse);
      expect(await h.upload(), isFalse);
      expect(await h.remove(), isFalse);

      _expectNoImageDispatch(h);
      expect(h.adapter.calls, isEmpty);
      expect(h.storage.events, isEmpty);
    });

    for (final role in ['driver', 'provider']) {
      test('verified $role is eligible', () async {
        final h = _Harness(role: role);
        await h.login();

        expect(h.session.canMutateProfileImage, isTrue);
        expect(h.session.profileImageError, isNull);
        _expectIdle(h);
      });
    }

    for (final role in ['admin', 'unexpected', 'Driver', '']) {
      test('role "$role" cannot dispatch image actions', () async {
        final h = _Harness(role: role);
        await h.login();

        final before = _AuthSnapshot(h);

        expect(h.session.canMutateProfileImage, isFalse);
        expect(await h.upload(), isFalse);
        expect(await h.remove(), isFalse);

        _expectNoImageDispatch(h);
        before.expectUnchanged(h);
      });
    }

    test(
      'controller rejects deliberately injected unverified identity',
      () async {
        final h = _Harness();

        h.auth.unverifiedLoginFixture = UserModel.fromJson(
          _account(verified: false),
        );

        await h.login();

        final before = _AuthSnapshot(h);

        expect(h.session.currentUser?.isEmailVerified, isFalse);
        expect(h.session.canMutateProfileImage, isFalse);
        expect(await h.upload(), isFalse);
        expect(await h.remove(), isFalse);

        _expectNoImageDispatch(h);
        before.expectUnchanged(h);
      },
    );

    for (final recovery in [
      SessionStatus.suppressed,
      SessionStatus.storageFailure,
      SessionStatus.temporaryFailure,
    ]) {
      test('${recovery.name} recovery cannot dispatch image actions', () async {
        final h = _Harness();

        h.storage.access = _accessA;
        h.storage.refresh = _refreshA;

        if (recovery == SessionStatus.suppressed) {
          h.storage.marker = true;
        } else if (recovery == SessionStatus.storageFailure) {
          h.storage.failReads = true;
        } else {
          h.savedIdentityReply = const _Reply(
            status: 503,
            body: {'detail': 'Fictional temporary failure.'},
          );
        }

        await h.restore();

        expect(h.session.status, recovery);
        expect(h.session.canMutateProfileImage, isFalse);

        final message = h.session.errorMessage;

        expect(await h.upload(), isFalse);
        expect(await h.remove(), isFalse);

        expect(h.session.errorMessage, message);
        _expectNoImageDispatch(h);
      });
    }

    test('Login identity validation blocks image actions', () async {
      final h = _Harness();
      final identity = h.gate();

      h.savedIdentityReply = _Reply(body: h.accountA, gate: identity);

      final login = h.login();
      await identity.reached;

      expect(h.session.isLoading, isTrue);
      expect(h.session.isAuthenticated, isFalse);
      expect(await h.upload(), isFalse);
      expect(await h.remove(), isFalse);
      _expectNoImageDispatch(h);

      identity.release();
      await login;
    });
  });

  group('Successful profile publication', () {
    for (final role in ['driver', 'provider']) {
      for (final removal in [false, true]) {
        test(
          '$role ${removal ? 'removal' : 'upload'} changes image only',
          () async {
            final h = _Harness(role: role);
            await h.login();

            final before = _AuthSnapshot(h);
            final expected = _userJson(h.session.currentUser!);

            h.imageReplies.add(
              _Reply(
                body: {
                  'user': {
                    ...expected,
                    'username': 'stale_response_username',
                    'email': 'stale@example.test',
                    'phone_number': '1111111111',
                    'profile_image': removal ? null : _newImage,
                  },
                },
              ),
            );

            expect(await (removal ? h.remove() : h.upload()), isTrue);

            _expectAccountFields(
              h.session.currentUser!,
              expected,
              image: removal ? null : _newImage,
            );

            expect(h.profile.uploadCalls, removal ? 0 : 1);
            expect(h.profile.removeCalls, removal ? 1 : 0);
            expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));
            expect(
              h.callsAt(ApiConfig.profileImageEndpoint).single.method,
              removal ? 'DELETE' : 'PATCH',
            );

            expect(h.session.profileImageError, isNull);
            _expectIdle(h);
            before.expectUnchanged(h);
          },
        );
      }
    }
  });

  group('Duplicate prevention and Logout availability', () {
    for (final firstRemoval in [false, true]) {
      test(
        '${firstRemoval ? 'removal' : 'upload'} blocks overlapping actions',
        () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedImage(h, removal: firstRemoval);
          final before = _AuthSnapshot(h);

          expect(h.session.isUpdatingProfileImage, isTrue);
          expect(h.session.isLoading, isFalse);
          expect(h.session.canMutateProfileImage, isFalse);

          expect(await h.upload(), isFalse);
          expect(await h.remove(), isFalse);

          expect(h.profile.uploadCalls, firstRemoval ? 0 : 1);
          expect(h.profile.removeCalls, firstRemoval ? 1 : 0);
          expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));

          before.expectUnchanged(h);

          pending.gate.release();
          expect(await pending.result, isTrue);
          _expectIdle(h);
        },
      );
    }

    test(
      'Logout finishes without waiting for delayed image response',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedImage(h);
        var imageFinished = false;
        final observedImage = pending.result.then((value) {
          imageFinished = true;
          return value;
        });

        final logout = h.logout();

        expect(h.session.isAuthenticated, isFalse);
        expect(h.session.currentUser, isNull);
        expect(h.session.isUpdatingProfileImage, isFalse);

        await logout;

        expect(imageFinished, isFalse);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);

        final message = h.session.errorMessage;
        final version = h.tokens.version;

        pending.gate.release();
        expect(await observedImage, isFalse);

        expect(h.tokens.version, version);
        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.currentUser, isNull);
        expect(h.session.errorMessage, message);
        expect(h.session.profileImageError, isNull);
        expect(h.storage.clearCalls, 1);
      },
    );

    test(
      'Logout from initial busy notification prevents service invocation',
      () async {
        final h = _Harness();
        await h.login();

        Future<void>? logout;

        void listener() {
          if (logout == null && h.session.isUpdatingProfileImage) {
            logout = h.logout();
          }
        }

        h.session.addListener(listener);

        expect(await h.upload(), isFalse);
        expect(logout, isNotNull);
        await logout!;

        _expectNoImageDispatch(h);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
      },
    );

    test(
      'Logout from completion notification prevents stale success reporting',
      () async {
        final h = _Harness();
        await h.login();

        Future<void>? logout;

        void listener() {
          if (logout == null &&
              h.session.isAuthenticated &&
              !h.session.isUpdatingProfileImage &&
              h.session.currentUser?.profileImage == _newImage) {
            logout = h.logout();
          }
        }

        h.session.addListener(listener);

        expect(await h.upload(), isFalse);
        expect(logout, isNotNull);
        await logout!;

        expect(h.profile.uploadCalls, 1);
        expect(h.session.currentUser, isNull);
        expect(h.session.logoutResult?.localCleanupVerified, isTrue);
      },
    );
  });

  group('Lifecycle and account isolation', () {
    for (final asB in [false, true]) {
      test(
        'old response cannot update ${asB ? 'Account B' : 'new Account A'}',
        () async {
          final h = _Harness();
          await h.login();

          final oldVersion = h.tokens.version;
          final pending = await _pausedImage(h);

          await h.login(asB: asB);

          expect(h.tokens.version, greaterThan(oldVersion));

          final current = h.session.currentUser;
          final before = _AuthSnapshot(h);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(identical(h.session.currentUser, current), isTrue);
          expect(h.session.currentUser?.id, asB ? 2 : 1);
          expect(h.session.profileImageError, isNull);
          _expectIdle(h);
          before.expectUnchanged(h);
        },
      );
    }

    test('old response cannot clear newer account busy state', () async {
      final h = _Harness();
      await h.login();

      final old = await _pausedImage(h);

      await h.login(asB: true);
      final newer = await _pausedImage(h);

      old.gate.release();
      expect(await old.result, isFalse);

      expect(h.session.currentUser?.id, 2);
      expect(h.session.isUpdatingProfileImage, isTrue);
      expect(h.session.profileImageError, isNull);

      newer.gate.release();
      expect(await newer.result, isTrue);

      expect(h.session.currentUser?.id, 2);
      expect(h.session.currentUser?.profileImage, _newImage);
      _expectIdle(h);
    });

    test('old response cannot clear newer account validation error', () async {
      final h = _Harness();
      await h.login();

      final old = await _pausedImage(h);

      await h.login(asB: true);

      h.imageReplies.add(
        const _Reply(
          status: 400,
          body: {
            'profile_image': ['Fictional validation error.'],
          },
        ),
      );

      expect(await h.upload(), isFalse);
      final error = h.session.profileImageError;
      final current = h.session.currentUser;

      expect(error?.statusCode, 400);

      old.gate.release();
      expect(await old.result, isFalse);

      expect(identical(h.session.profileImageError, error), isTrue);
      expect(identical(h.session.currentUser, current), isTrue);
    });

    test('disposal prevents late publication and notifications', () async {
      final h = _Harness();
      await h.login();

      final pending = await _pausedImage(h);
      var notifications = 0;

      h.session.addListener(() => notifications++);

      final before = notifications;
      h.disposeController();

      pending.gate.release();
      expect(await pending.result, isFalse);
      expect(notifications, before);
      expect(h.storage.clearCalls, 0);
    });

    test(
      'external session invalidation detaches pending image operation',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedImage(h);

        h.tokens.beginLifecycle();

        expect(h.session.currentUser, isNull);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.session.isUpdatingProfileImage, isFalse);
        expect(h.session.profileImageError, isNull);

        final before = _AuthSnapshot(h);

        pending.gate.release();
        expect(await pending.result, isFalse);
        before.expectUnchanged(h);
      },
    );

    test('password reset prevents late image publication', () async {
      final h = _Harness();
      await h.login();

      final pending = await _pausedImage(h);

      final reset = await h.track(
        h.auth.confirmPasswordReset(
          uid: 'fictional-uid',
          token: 'fictional-reset-label',
          newPassword: 'fictional-password-input',
          newPasswordConfirm: 'fictional-password-input',
        ),
      );

      expect(reset.localTokensCleared, isTrue);
      expect(h.session.currentUser, isNull);
      expect(h.session.isAuthenticated, isFalse);

      final before = _AuthSnapshot(h);

      pending.gate.release();
      expect(await pending.result, isFalse);

      expect(h.session.currentUser, isNull);
      expect(h.session.profileImageError, isNull);
      before.expectUnchanged(h);
    });

    test(
      'restoration supersedes image work without stale busy state',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedImage(h);
        final identity = h.gate();

        h.savedIdentityReply = _Reply(body: h.accountA, gate: identity);

        final restoration = h.restore();
        await identity.reached;

        expect(h.session.status, SessionStatus.checking);
        expect(h.session.isUpdatingProfileImage, isFalse);
        expect(h.session.canMutateProfileImage, isFalse);
        expect(await h.upload(), isFalse);

        identity.release();
        await restoration;

        final current = h.session.currentUser;
        final before = _AuthSnapshot(h);

        pending.gate.release();
        expect(await pending.result, isFalse);

        expect(identical(h.session.currentUser, current), isTrue);
        expect(h.session.canMutateProfileImage, isTrue);
        before.expectUnchanged(h);
      },
    );

    test(
      'showLogin detaches profile work without publishing its response',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedImage(h);
        h.session.showLogin();

        final before = _AuthSnapshot(h);

        pending.gate.release();
        expect(await pending.result, isFalse);

        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.currentUser, isNull);
        expect(h.session.profileImageError, isNull);
        before.expectUnchanged(h);
      },
    );
  });

  group('Returned identity validation', () {
    for (final kind in ['wrong ID', 'wrong role', 'unverified']) {
      test('$kind response cannot replace accepted account', () async {
        final h = _Harness();
        await h.login();

        final current = h.session.currentUser;
        final before = _AuthSnapshot(h);
        final returned = _userJson(current!);

        if (kind == 'wrong ID') {
          returned['id'] = 2;
        } else if (kind == 'wrong role') {
          returned['role'] = 'provider';
        } else {
          returned['is_email_verified'] = false;
        }

        returned['profile_image'] = _newImage;

        h.imageReplies.add(_Reply(body: {'user': returned}));

        expect(await h.upload(), isFalse);

        expect(identical(h.session.currentUser, current), isTrue);
        expect(
          h.session.profileImageError?.userMessage,
          contains('did not match your accepted account'),
        );
        expect(h.session.isAuthenticated, isTrue);
        _expectIdle(h);
        before.expectUnchanged(h);
      });
    }
  });

  group('Runtime renewal ordering', () {
    test(
      'upload publishes while renewal commit waits; old image cannot return',
      () async {
        final h = _Harness();
        await h.login();

        final version = h.tokens.version;
        final revision = h.tokens.activeCredentialSnapshot!.revision;
        final pending = await _pausedImage(h);
        final commit = h.gate();

        h.storage.nextAccessWriteGate = commit;
        h.renewedIdentityReply = _Reply(body: h.accountA);

        final renewal = h.renew();
        await commit.reached;

        // Staged /me/ has completed; credential commit is paused.
        expect(h.tokens.activeTokens, isNull);

        pending.gate.release();
        expect(await pending.result, isTrue);
        expect(h.session.currentUser?.profileImage, _newImage);

        commit.release();
        await renewal;

        expect(h.session.currentUser?.profileImage, _newImage);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.tokens.version, version);
        expect(h.tokens.activeCredentialSnapshot?.revision, revision + 1);
        expect(h.storage.access, _renewedAccessA);
        expect(h.storage.clearCalls, 0);
      },
    );

    test(
      'renewal first preserves latest non-image fields when upload finishes',
      () async {
        final h = _Harness();
        await h.login();

        final pending = await _pausedImage(h);
        final renewed = {
          ...h.accountA,
          'username': 'renewed_fictional_name',
          'email': 'renewed@example.test',
          'phone_number': '2222222222',
          'profile_image': _remoteImage,
        };

        h.renewedIdentityReply = _Reply(body: renewed);
        await h.renew();

        _expectAccountFields(h.session.currentUser!, renewed, image: _oldImage);

        pending.gate.release();
        expect(await pending.result, isTrue);

        _expectAccountFields(h.session.currentUser!, renewed, image: _newImage);
      },
    );

    test(
      'mutation beginning during renewal waits and dispatches once',
      () async {
        final h = _Harness();
        await h.login();

        final refresh = h.gate();
        final image = h.gate();

        h.refreshReply = _Reply(
          body: const {'access': _renewedAccessA},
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
        expect(h.profile.uploadCalls, 0);

        refresh.release();
        await renewal;
        await image.reached;

        expect(h.profile.uploadCalls, 1);
        expect(h.session.currentUser?.profileImage, _oldImage);
        expect(h.session.isLoading, isFalse);

        image.release();
        expect(await mutation, isTrue);

        expect(h.session.currentUser?.profileImage, _newImage);
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), hasLength(1));
        expect(h.runtimeCallbacks, 0);
      },
    );

    for (final failure in [
      const _Reply(
        status: 400,
        body: {
          'profile_image': ['Fictional rejected image.'],
        },
      ),
      const _Reply(failure: DioExceptionType.receiveTimeout),
    ]) {
      test(
        '${failure.failure == null ? 'rejected' : 'uncertain'} mutation '
        'cannot let overlapping renewal overwrite the current image',
        () async {
          final h = _Harness();
          await h.login();

          final image = h.gate();
          final commit = h.gate();

          h.imageReplies.add(
            _Reply(
              status: failure.status,
              body: failure.body,
              failure: failure.failure,
              gate: image,
            ),
          );

          final mutation = h.upload();
          await image.reached;

          h.storage.nextAccessWriteGate = commit;
          h.renewedIdentityReply = _Reply(
            body: {...h.accountA, 'profile_image': _remoteImage},
          );

          final renewal = h.renew();
          await commit.reached;

          image.release();
          expect(await mutation, isFalse);

          final profileError = h.session.profileImageError;
          expect(profileError, isNotNull);

          commit.release();
          await renewal;

          expect(h.session.currentUser?.profileImage, _oldImage);
          expect(identical(h.session.profileImageError, profileError), isTrue);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.storage.clearCalls, 0);
        },
      );
    }

    test('non-overlapping renewal accepts validated profile data', () async {
      final h = _Harness();
      await h.login();

      expect(await h.upload(), isTrue);

      final renewed = {
        ...h.accountA,
        'username': 'later_verified_name',
        'profile_image': _remoteImage,
      };

      h.renewedIdentityReply = _Reply(body: renewed);
      await h.renew();

      _expectAccountFields(
        h.session.currentUser!,
        renewed,
        image: _remoteImage,
      );
      expect(h.session.isAuthenticated, isTrue);
    });

    for (final roles in [
      ['driver', 'provider'],
      ['provider', 'driver'],
      ['driver', 'admin'],
      ['provider', 'admin'],
    ]) {
      test(
        '${roles[0]} to ${roles[1]} uses renewed image and detaches mutation',
        () async {
          final h = _Harness(role: roles[0]);
          await h.login();

          final pending = await _pausedImage(h);
          final version = h.tokens.version;
          final revision = h.tokens.activeCredentialSnapshot!.revision;
          final renewed = {
            ...h.accountA,
            'role': roles[1],
            'profile_image': _remoteImage,
          };

          h.renewedIdentityReply = _Reply(body: renewed);
          await h.renew();

          _expectAccountFields(
            h.session.currentUser!,
            renewed,
            image: _remoteImage,
          );

          expect(h.session.isUpdatingProfileImage, isFalse);
          expect(h.session.profileImageError, isNull);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.tokens.version, version);
          expect(h.tokens.activeCredentialSnapshot?.revision, revision + 1);
          expect(h.storage.access, _renewedAccessA);
          expect(h.storage.clearCalls, 0);

          final current = h.session.currentUser;

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(identical(h.session.currentUser, current), isTrue);
          expect(h.session.currentUser?.profileImage, _remoteImage);
        },
      );
    }

    test(
      'mutation waiting on role-changing renewal is never dispatched',
      () async {
        final h = _Harness();
        await h.login();

        final refresh = h.gate();

        h.refreshReply = _Reply(
          body: const {'access': _renewedAccessA},
          gate: refresh,
        );
        h.renewedIdentityReply = _Reply(
          body: {
            ...h.accountA,
            'role': 'provider',
            'profile_image': _remoteImage,
          },
        );

        final renewal = h.renew();
        await refresh.reached;

        final mutation = h.upload();
        expect(h.profile.uploadCalls, 0);

        refresh.release();
        await renewal;

        expect(await mutation, isFalse);
        _expectNoImageDispatch(h);

        expect(h.session.currentUser?.role, 'provider');
        expect(h.session.currentUser?.profileImage, _remoteImage);
        expect(h.session.canMutateProfileImage, isTrue);
      },
    );

    for (final reply in [
      const _Reply(status: 503, body: {'detail': _privateMarker}),
      const _Reply(status: 429, body: {'detail': _privateMarker}),
      const _Reply(failure: DioExceptionType.receiveTimeout),
      const _Reply(failure: DioExceptionType.connectionError),
    ]) {
      test('existing renewal ${reply.failure?.name ?? reply.status} failure '
          'reports image action not started', () async {
        final h = _Harness();
        await h.login();

        final before = _AuthSnapshot(h);
        final refresh = h.gate();

        h.refreshReply = _Reply(
          status: reply.status,
          body: reply.body,
          failure: reply.failure,
          gate: refresh,
        );

        final renewal = h.renew();
        final checkedRenewal = expectLater(
          renewal,
          _apiFailure(reply.failure == null ? reply.status : null),
        );

        await refresh.reached;

        final mutation = h.upload();

        refresh.release();
        await checkedRenewal;

        expect(await mutation, isFalse);
        _expectNoImageDispatch(h);
        _expectNotStarted(
          h,
          status: reply.failure == null ? reply.status : null,
        );

        expect(
          h.session.profileImageError?.userMessage,
          contains('Session renewal could not be completed'),
        );
        expect(h.session.isAuthenticated, isTrue);
        expect(h.tokens.version, before.version);
        expect(h.tokens.activeCredentialSnapshot?.revision, before.revision);
        expect(h.storage.access, before.access);
        expect(h.storage.refresh, before.refresh);
        expect(h.storage.events, before.storageEvents);
        expect(h.storage.clearCalls, 0);
      });
    }

    test(
      'renewal rejection owns recovery without a competing profile error',
      () async {
        final h = _Harness();
        await h.login();

        final refresh = h.gate();

        h.refreshReply = _Reply(
          status: 401,
          body: const {'detail': 'Fictional rejected refresh token.'},
          gate: refresh,
        );

        final renewal = h.renew();
        final checkedRenewal = expectLater(renewal, _apiFailure(401));

        await refresh.reached;
        final mutation = h.upload();

        refresh.release();
        await checkedRenewal;

        expect(await mutation, isFalse);
        _expectNoImageDispatch(h);

        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.currentUser, isNull);
        expect(h.session.profileImageError, isNull);
        expect(h.session.errorMessage, contains('Please sign in again'));
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.clearCalls, 1);
      },
    );
  });

  group('Profile error handling without credential mutation', () {
    for (final invalid in ['empty', 'oversized', 'extension']) {
      test('local $invalid validation preserves useful feedback', () async {
        final h = _Harness();
        await h.login();

        final before = _AuthSnapshot(h);

        final bytes = invalid == 'empty'
            ? Uint8List(0)
            : invalid == 'oversized'
            ? Uint8List(ProfileService.maxProfileImageBytes + 1)
            : _bytes();

        expect(
          await h.upload(
            bytes: bytes,
            fileName: invalid == 'extension'
                ? 'fictional.gif'
                : 'fictional.png',
          ),
          isFalse,
        );

        expect(h.profile.uploadCalls, 1);
        expect(h.callsAt(ApiConfig.profileImageEndpoint), isEmpty);
        expect(
          h.session.profileImageError?.firstErrorFor('profile_image'),
          isNotNull,
        );
        expect(
          h.session.profileImageError?.userMessage,
          isNot(contains('may already have been saved')),
        );

        _expectIdle(h);
        before.expectUnchanged(h);
      });
    }

    for (final method in ['PATCH', 'DELETE']) {
      for (final status in [400, 401, 403, 429]) {
        test('$method HTTP $status is not replayed or refreshed', () async {
          final h = _Harness();
          await h.login();

          final before = _AuthSnapshot(h);
          final current = h.session.currentUser;

          h.imageReplies.add(
            _Reply(
              status: status,
              body: const {
                'profile_image': ['Fictional image validation feedback.'],
              },
            ),
          );

          expect(await (method == 'PATCH' ? h.upload() : h.remove()), isFalse);

          expect(h.session.profileImageError?.statusCode, status);
          expect(identical(h.session.currentUser, current), isTrue);
          expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));

          if (status == 400) {
            expect(
              h.session.profileImageError?.firstErrorFor('profile_image'),
              'Fictional image validation feedback.',
            );
          } else {
            expect(h.session.profileImageError?.fieldErrors, isEmpty);
          }

          expect(
            h.session.profileImageError?.userMessage,
            isNot(contains('may already have been saved')),
          );

          _expectIdle(h);
          before.expectUnchanged(h);
        });
      }

      for (final reply in [
        const _Reply(failure: DioExceptionType.receiveTimeout),
        const _Reply(failure: DioExceptionType.connectionError),
        const _Reply(status: 500, body: {'detail': _privateMarker}),
        const _Reply(status: 503, body: {'detail': _privateMarker}),
        const _Reply(
          body: {
            'user': {'id': 1},
          },
        ),
      ]) {
        test('$method ${reply.failure?.name ?? reply.status} '
            'unconfirmed result preserves session', () async {
          final h = _Harness();
          await h.login();

          final before = _AuthSnapshot(h);
          final current = h.session.currentUser;

          h.imageReplies.add(reply);

          expect(await (method == 'PATCH' ? h.upload() : h.remove()), isFalse);

          _expectUnconfirmed(
            h,
            status: reply.failure == null ? reply.status : null,
          );

          expect(identical(h.session.currentUser, current), isTrue);
          expect(h.session.isAuthenticated, isTrue);
          expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(1));

          _expectIdle(h);
          before.expectUnchanged(h);
        });
      }
    }
  });

  group('Logout recovery remains authoritative', () {
    for (final storageFailure in [false, true]) {
      test(
        '${storageFailure ? 'storageFailure' : 'suppressed'} Logout recovery '
        'cannot be overwritten by a late image response',
        () async {
          final h = _Harness();
          await h.login();

          final pending = await _pausedImage(h);

          if (storageFailure) {
            h.storage.failVerificationAfterClear = true;
          } else {
            h.storage.leaveRefresh = true;
          }

          await h.logout();

          expect(
            h.session.status,
            storageFailure
                ? SessionStatus.storageFailure
                : SessionStatus.suppressed,
          );
          expect(h.session.canRetryLogoutCleanup, isTrue);
          expect(h.session.canMutateProfileImage, isFalse);

          final message = h.session.errorMessage;
          final result = h.session.logoutResult;
          final before = _AuthSnapshot(h);

          pending.gate.release();
          expect(await pending.result, isFalse);

          expect(h.session.errorMessage, message);
          expect(identical(h.session.logoutResult, result), isTrue);
          expect(h.session.profileImageError, isNull);
          expect(h.session.currentUser, isNull);
          before.expectUnchanged(h);

          final calls = h.callsAt(ApiConfig.profileImageEndpoint).length;

          expect(await h.upload(), isFalse);
          expect(await h.remove(), isFalse);

          expect(h.callsAt(ApiConfig.profileImageEndpoint), hasLength(calls));
          expect(h.session.errorMessage, message);

          h.storage.leaveRefresh = false;
          h.storage.failVerificationAfterClear = false;

          final version = h.tokens.version;
          await h.track(h.session.retryLogoutCleanup());

          expect(h.tokens.version, version);
          expect(h.session.logoutResult?.localCleanupVerified, isTrue);
          expect(h.session.profileImageError, isNull);
          expect(h.session.isUpdatingProfileImage, isFalse);
          expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        },
      );
    }
  });
}
