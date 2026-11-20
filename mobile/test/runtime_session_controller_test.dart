import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/main.dart';
import 'package:roadassist_mobile/screens/admin/admin_info_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/screens/driver/driver_home_screen.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/screens/shared/startup_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Deliberately invalid labels. These are not JWTs or real credentials.
const _oldAccess = 'fixture-account-a-old-access';
const _newAccess = 'fixture-account-a-new-access';
const _refreshA = 'fixture-account-a-refresh';
const _accessB = 'fixture-account-b-access';
const _refreshB = 'fixture-account-b-refresh';

const _watchdog = Duration(seconds: 5);

Map<String, dynamic> _user({
  required int id,
  required String role,
  String? username,
}) {
  return {
    'id': id,
    'username': username ?? 'fictional_user_$id',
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
    addTearDown(finish);
  }

  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future.timeout(_watchdog);

  Future<void> pause() {
    if (!_entered.isCompleted) {
      _entered.complete();
    }

    return _released.future;
  }

  void finish() {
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

  bool leaveRefreshAfterClear = false;
  bool failReadsAfterClear = false;
  bool throwAfterClear = false;
  bool failMarkerWrites = false;

  bool failNextAccessWrite = false;
  bool failNextRefreshWrite = false;

  _Gate? pauseClear;
  _Gate? pauseAccessWrite;

  final accessWriteAttempts = <String>[];
  final refreshWriteAttempts = <String>[];
  final events = <String>[];

  @override
  Future<String?> readAccessToken() async {
    events.add('read:access');

    if (failReadsAfterClear && clearCalls > 0) {
      throw StateError('Simulated cleanup verification failure.');
    }

    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read:refresh');

    if (failReadsAfterClear && clearCalls > 0) {
      throw StateError('Simulated cleanup verification failure.');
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
    events.add('marker:$suppressed');

    if (failMarkerWrites) {
      throw StateError('Simulated marker write failure.');
    }

    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    accessWriteAttempts.add(token);

    final gate = pauseAccessWrite;
    pauseAccessWrite = null;

    if (gate != null) {
      await gate.pause();
    }

    if (failNextAccessWrite) {
      failNextAccessWrite = false;
      throw StateError('Simulated access write failure.');
    }

    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refreshWriteAttempts.add(token);

    if (failNextRefreshWrite) {
      failNextRefreshWrite = false;
      throw StateError('Simulated refresh write failure.');
    }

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

    access = null;

    if (!leaveRefreshAfterClear) {
      refresh = null;
    }

    events.add('clear:done');

    if (throwAfterClear) {
      throw StateError('Simulated native deletion failure.');
    }
  }
}

class _Call {
  _Call(RequestOptions options)
    : method = options.method.toUpperCase(),
      path = options.uri.path,
      headers = Map<String, dynamic>.from(options.headers),
      query = Map<String, dynamic>.from(options.queryParameters),
      data = options.data;

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Map<String, dynamic> query;
  final Object? data;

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

// Instrumentation only: restoration still delegates to production code.
class _ObservedAuthService extends AuthService {
  _ObservedAuthService(super.api, super.storage);

  int restorationCalls = 0;

  @override
  Future<SessionRestorationResult> restoreSession({required int version}) {
    restorationCalls++;
    return super.restoreSession(version: version);
  }
}

class _Harness {
  _Harness({String role = 'driver'})
    : originalUser = _user(id: 1, role: role),
      accountB = _user(id: 2, role: 'provider') {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
          // Must be removed/replaced by the real interceptor.
          'Authorization': 'Bearer fixture-stale-default-header',
        },
      ),
    );

    adapter.respond = defaultReply;
    dio.httpClientAdapter = adapter;

    api = ApiClient(storage, dio: dio);
    auth = _ObservedAuthService(api, storage);
    session = SessionController(auth);

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbackCalls++;

      return session.renewAuthenticatedSession(version: version);
    });

    addTearDown(() {
      disposeController();
      api.sessionTokens.dispose();
      dio.close(force: true);
    });
  }

  final storage = _MemoryStorage();
  final adapter = _RecordingAdapter();

  final Map<String, dynamic> originalUser;
  final Map<String, dynamic> accountB;

  Map<String, dynamic>? renewedUser;

  late final Dio dio;
  late final ApiClient api;
  late final _ObservedAuthService auth;
  late final SessionController session;

  _Gate? refreshGate;
  _Gate? identityGate;

  int refreshStatus = 200;
  int? identityFailureStatus;
  DioExceptionType? refreshTransportFailure;
  DioExceptionType? identityTransportFailure;

  bool expireOldAccess = false;
  bool _controllerDisposed = false;

  int runtimeCallbackCalls = 0;

  SessionTokenCoordinator get tokens => api.sessionTokens;

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  Future<void> loginA() async {
    final accepted = await session.login(
      email: originalUser['email'] as String,
      password: 'fictional-login-input',
    );

    expect(accepted, isTrue);
    expect(session.isAuthenticated, isTrue);
  }

  Future<void> loginB() async {
    final accepted = await session.login(
      email: accountB['email'] as String,
      password: 'fictional-login-input',
    );

    expect(accepted, isTrue);
    expect(session.currentUser?.id, 2);
    expect(session.isAuthenticated, isTrue);
  }

  Future<void> renew() {
    return session.renewAuthenticatedSession(version: tokens.version);
  }

  void disposeController() {
    if (_controllerDisposed) {
      return;
    }

    _controllerDisposed = true;
    session.dispose();
  }

  Future<ResponseBody> defaultReply(RequestOptions options, _Call call) async {
    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      final body = call.data as Map;
      final isB = body['email'] == accountB['email'];

      return _json(200, {
        'access': isB ? _accessB : _oldAccess,
        'refresh': isB ? _refreshB : _refreshA,
        'user': isB ? accountB : originalUser,
      });
    }

    if (call.method == 'POST' && call.path == ApiConfig.tokenRefreshEndpoint) {
      final gate = refreshGate;

      if (gate != null) {
        await gate.pause();
      }

      final failure = refreshTransportFailure;

      if (failure != null) {
        throw DioException(requestOptions: options, type: failure);
      }

      if (refreshStatus != 200) {
        return _json(refreshStatus, {'detail': 'Simulated renewal failure.'});
      }

      // Matches the current backend: no refresh rotation.
      return _json(200, {'access': _newAccess});
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      if (call.authorization == 'Bearer $_newAccess') {
        final gate = identityGate;

        if (gate != null) {
          await gate.pause();
        }

        final failure = identityTransportFailure;

        if (failure != null) {
          throw DioException(requestOptions: options, type: failure);
        }

        final failureStatus = identityFailureStatus;

        if (failureStatus != null) {
          return _json(failureStatus, {
            'detail': 'Simulated identity-validation failure.',
          });
        }

        return _json(200, renewedUser ?? originalUser);
      }

      if (call.authorization == 'Bearer $_accessB') {
        return _json(200, accountB);
      }

      if (call.authorization == 'Bearer $_oldAccess' && !expireOldAccess) {
        return _json(200, originalUser);
      }

      return _json(401, {'detail': 'Access token expired.'});
    }

    if (call.method == 'POST' &&
        call.path == ApiConfig.passwordResetConfirmEndpoint) {
      return _json(200, {
        'message': 'Password reset successful. Please sign in.',
      });
    }

    if (call.path == ApiConfig.healthEndpoint) {
      return _json(200, {'status': 'ok'});
    }

    throw StateError('Unexpected fixture endpoint: ${call.path}');
  }
}

Widget _buildGate(_Harness h) {
  return MultiProvider(
    providers: [
      Provider<AuthService>.value(value: h.auth),
      ChangeNotifierProvider<SessionController>.value(value: h.session),
    ],
    child: const MaterialApp(home: SessionGate()),
  );
}

void _expectNoAuthenticatedContent() {
  expect(find.byType(DriverHomeScreen), findsNothing);
  expect(find.byType(ProviderHomeScreen), findsNothing);
  expect(find.byType(AdminInfoScreen), findsNothing);

  expect(find.byKey(const Key('driver_home_content')), findsNothing);
  expect(find.byKey(const Key('provider_home_content')), findsNothing);
  expect(find.byKey(const Key('admin_info_content')), findsNothing);
  expect(find.byKey(const Key('unsupported_account_content')), findsNothing);

  expect(find.byKey(const Key('authenticated_logout_button')), findsNothing);
}

void _expectDriverDestination() {
  expect(find.byType(DriverHomeScreen), findsOneWidget);
  expect(find.byKey(const Key('driver_home_content')), findsOneWidget);
  expect(find.byKey(const Key('driver_home_heading')), findsOneWidget);
  expect(find.byKey(const Key('driver_home_welcome')), findsOneWidget);
  expect(find.byKey(const Key('driver_home_account_type')), findsOneWidget);

  expect(find.text('Driver Home'), findsOneWidget);
  expect(find.text('Driver Account'), findsOneWidget);

  expect(find.byType(ProviderHomeScreen), findsNothing);
  expect(find.byType(AdminInfoScreen), findsNothing);
  expect(find.byKey(const Key('provider_home_content')), findsNothing);
  expect(find.byKey(const Key('admin_info_content')), findsNothing);
  expect(find.byKey(const Key('unsupported_account_content')), findsNothing);

  expect(find.byType(LoginScreen), findsNothing);
  // Driver/Provider Logout is available only after opening Profile.
  expect(find.byKey(const Key('account_profile_button')), findsOneWidget);
  expect(find.byKey(const Key('authenticated_logout_button')), findsNothing);
}

void _expectSignedOut(_Harness h) {
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.currentUser, isNull);
  expect(h.session.status, SessionStatus.signedOut);
  expect(h.session.isLoading, isFalse);
  expect(h.tokens.activeCredentialSnapshot, isNull);
}

void _expectStorageRecovery(_Harness h) {
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.currentUser, isNull);
  expect(h.session.status, SessionStatus.storageFailure);
  expect(h.session.isLoading, isFalse);
  expect(h.session.errorMessage, isNotNull);
  expect(h.tokens.activeCredentialSnapshot, isNull);
}

void main() {
  group('SessionController runtime renewal', () {
    for (final role in ['driver', 'provider']) {
      test(
        '$role renewal preserves lifecycle and accepts verified profile updates',
        () async {
          final h = _Harness(role: role);
          await h.loginA();

          final version = h.tokens.version;
          final before = h.tokens.activeCredentialSnapshot!;
          var lifecycleChanges = 0;

          h.tokens.addListener(() => lifecycleChanges++);

          h.renewedUser = {
            ...h.originalUser,
            'username': 'updated_fictional_$role',
            'phone_number': '0000000001',
            'profile_image': null,
          };

          await h.renew();

          expect(h.session.isAuthenticated, isTrue);
          expect(h.session.status, SessionStatus.authenticated);
          expect(h.session.isLoading, isFalse);
          expect(h.session.errorMessage, isNull);

          expect(h.session.currentUser?.id, 1);
          expect(h.session.currentUser?.role, role);
          expect(h.session.currentUser?.isEmailVerified, isTrue);
          expect(h.session.currentUser?.username, 'updated_fictional_$role');
          expect(h.session.currentUser?.phoneNumber, '0000000001');

          expect(h.tokens.version, version);
          expect(lifecycleChanges, 0);
          expect(
            h.tokens.activeCredentialSnapshot?.revision,
            before.revision + 1,
          );

          expect(h.storage.access, _newAccess);
          expect(h.storage.refresh, _refreshA);
          expect(h.storage.marker, isFalse);
          expect(h.storage.clearCalls, 0);

          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint).length, 1);
          expect(h.callsAt(ApiConfig.loginEndpoint).length, 1);
          expect(h.callsAt(ApiConfig.logoutEndpoint), isEmpty);
          expect(h.auth.restorationCalls, 0);
        },
      );
    }

    test(
      'real ApiClient callback renews controller and replays GET once',
      () async {
        final h = _Harness();
        await h.loginA();

        final version = h.tokens.version;
        h.expireOldAccess = true;

        final response = await h.api.get(
          ApiConfig.meEndpoint,
          queryParameters: {'runtime_probe': true},
        );

        expect(response.statusCode, 200);
        expect(h.runtimeCallbackCalls, 1);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser?.id, 1);
        expect(h.tokens.version, version);

        final ordinaryGets = h
            .callsAt(ApiConfig.meEndpoint)
            .where((call) => call.query['runtime_probe'] == true);

        expect(ordinaryGets.map((call) => call.authorization).toList(), [
          'Bearer $_oldAccess',
          'Bearer $_newAccess',
        ]);

        final refresh = h.callsAt(ApiConfig.tokenRefreshEndpoint);
        expect(refresh.length, 1);
        expect(refresh.single.authorizationValues, isEmpty);
        expect(refresh.single.data, {'refresh': _refreshA});

        final stagedRenewalValidation = h
            .callsAt(ApiConfig.meEndpoint)
            .where(
              (call) =>
                  !call.query.containsKey('runtime_probe') &&
                  call.authorization == 'Bearer $_newAccess',
            );

        expect(stagedRenewalValidation.length, 1);

        for (final call in h.adapter.calls) {
          if (ApiConfig.isPublicEndpoint(call.path)) {
            expect(call.authorizationValues, isEmpty);
          }
        }

        expect(h.storage.clearCalls, 0);
        expect(h.auth.restorationCalls, 0);
      },
    );

    test(
      'identity mismatch is rejected before candidate credentials are written',
      () async {
        final h = _Harness();
        await h.loginA();

        final version = h.tokens.version;
        final writesBefore = h.storage.accessWriteAttempts.length;
        final refreshWritesBefore = h.storage.refreshWriteAttempts.length;

        h.renewedUser = h.accountB;

        await expectLater(
          h.renew(),
          throwsA(isA<SessionIdentityMismatchException>()),
        );

        _expectSignedOut(h);

        expect(h.tokens.version, version + 1);
        expect(h.storage.accessWriteAttempts.length, writesBefore);
        expect(h.storage.refreshWriteAttempts.length, refreshWritesBefore);
        expect(h.storage.accessWriteAttempts, isNot(contains(_newAccess)));

        expect(h.storage.clearCalls, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);
      },
    );

    test('unverified renewed identity is not accepted', () async {
      final h = _Harness();
      await h.loginA();

      final writesBefore = h.storage.accessWriteAttempts.length;

      h.renewedUser = {...h.originalUser, 'is_email_verified': false};

      await expectLater(h.renew(), _apiFailure(401));

      _expectSignedOut(h);
      expect(h.storage.accessWriteAttempts.length, writesBefore);
      expect(h.storage.clearCalls, 1);
      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);
    });

    for (final stage in ['refresh', 'identity']) {
      for (final status in [429, 500, 503]) {
        test(
          '$stage HTTP $status preserves authenticated state and credentials',
          () async {
            final h = _Harness();
            await h.loginA();

            final version = h.tokens.version;
            final user = h.session.currentUser;
            final revision = h.tokens.activeCredentialSnapshot!.revision;
            final writesBefore = h.storage.accessWriteAttempts.length;

            if (stage == 'refresh') {
              h.refreshStatus = status;
            } else {
              h.identityFailureStatus = status;
            }

            await expectLater(h.renew(), _apiFailure(status));

            expect(h.session.isAuthenticated, isTrue);
            expect(h.session.status, SessionStatus.authenticated);
            expect(h.session.currentUser, same(user));
            expect(h.session.isLoading, isFalse);

            expect(h.tokens.version, version);
            expect(h.tokens.activeCredentialSnapshot?.revision, revision);
            expect(h.tokens.activeTokens?.accessToken, _oldAccess);
            expect(h.storage.access, _oldAccess);
            expect(h.storage.refresh, _refreshA);
            expect(h.storage.marker, isFalse);
            expect(h.storage.clearCalls, 0);
            expect(h.storage.accessWriteAttempts.length, writesBefore);
            expect(h.callsAt(ApiConfig.tokenRefreshEndpoint).length, 1);
            expect(h.auth.restorationCalls, 0);
          },
        );
      }

      for (final failure in [
        DioExceptionType.connectionError,
        DioExceptionType.receiveTimeout,
      ]) {
        test('$stage $failure preserves recoverable session', () async {
          final h = _Harness();
          await h.loginA();

          final version = h.tokens.version;
          final user = h.session.currentUser;

          if (stage == 'refresh') {
            h.refreshTransportFailure = failure;
          } else {
            h.identityTransportFailure = failure;
          }

          await expectLater(h.renew(), _apiFailure(null));

          expect(h.session.isAuthenticated, isTrue);
          expect(h.session.status, SessionStatus.authenticated);
          expect(h.session.currentUser, same(user));
          expect(h.tokens.version, version);

          expect(h.storage.access, _oldAccess);
          expect(h.storage.refresh, _refreshA);
          expect(h.storage.marker, isFalse);
          expect(h.storage.clearCalls, 0);
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint).length, 1);
        });
      }
    }

    test(
      'concurrent calls share renewal while token commit hides credentials',
      () async {
        final h = _Harness();
        await h.loginA();

        final version = h.tokens.version;
        final revision = h.tokens.activeCredentialSnapshot!.revision;
        final commit = _Gate();

        h.storage.pauseAccessWrite = commit;

        final first = h.renew();
        final second = h.renew();

        expect(identical(first, second), isTrue);

        final results = Future.wait([first, second]);

        await commit.reached;

        expect(h.tokens.activeTokens, isNull);
        expect(h.storage.marker, isTrue);

        final third = h.renew();

        expect(identical(first, third), isTrue);

        commit.finish();

        await results;
        await third;

        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint).length, 1);
        expect(h.storage.accessWriteAttempts.length, 2);
        expect(h.tokens.activeCredentialSnapshot?.revision, revision + 1);
        expect(h.tokens.version, version);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.storage.clearCalls, 0);
      },
    );

    testWidgets(
      '401 callers share cleanup and authenticated UI disappears before deletion',
      (tester) async {
        final h = _Harness();

        await tester.runAsync(() async {
          await h.loginA();
        });

        await tester.pumpWidget(_buildGate(h));
        await tester.pump();

        _expectDriverDestination();
        expect(find.text('Welcome, fictional_user_1'), findsOneWidget);

        final version = h.tokens.version;
        late final _Gate cleanup;

        h.refreshStatus = 401;

        late Future<List<void>> outcomes;

        await tester.runAsync(() async {
          // Create the cleanup gate in the same asynchronous
          // environment used by the renewal operation.
          cleanup = _Gate();
          h.storage.pauseClear = cleanup;

          final first = h.renew();
          final second = h.renew();

          expect(identical(first, second), isTrue);

          outcomes = Future.wait<void>([
            expectLater(first, _apiFailure(401)),
            expectLater(second, _apiFailure(401)),
          ]);

          await cleanup.reached;
        });

        await tester.pump();

        expect(h.session.isAuthenticated, isFalse);
        expect(h.session.currentUser, isNull);
        expect(h.session.status, SessionStatus.checking);
        expect(h.session.isLoading, isTrue);
        expect(h.tokens.activeTokens, isNull);
        expect(h.tokens.version, version + 1);

        expect(h.storage.marker, isTrue);
        expect(h.storage.access, _oldAccess);
        expect(h.storage.refresh, _refreshA);

        expect(find.byType(StartupScreen), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        _expectNoAuthenticatedContent();
        expect(find.byType(LoginScreen), findsNothing);

        // Cleanup already invalidated this lifecycle. A later callback
        // must not start another renewal or another deletion.
        await expectLater(
          h.session.renewAuthenticatedSession(version: version),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        cleanup.finish();

        await tester.runAsync(() async {
          cleanup.finish();
          await outcomes;
        });

        await tester.pump();

        _expectSignedOut(h);
        expect(find.byType(LoginScreen), findsOneWidget);
        _expectNoAuthenticatedContent();

        expect(h.storage.clearCalls, 1);
        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint).length, 1);
        expect(h.storage.access, isNull);
        expect(h.storage.refresh, isNull);
        expect(h.storage.marker, isTrue);

        final deletionIndex = h.storage.events.lastIndexOf('clear:done');
        final verification = h.storage.events.skip(deletionIndex + 1);

        expect(
          verification,
          containsAllInOrder(['read:access', 'read:refresh']),
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test('verified leftover credentials produce suppressed recovery', () async {
      final h = _Harness();
      await h.loginA();

      h.refreshStatus = 401;
      h.storage.leaveRefreshAfterClear = true;

      await expectLater(h.renew(), _apiFailure(401));

      expect(h.session.isAuthenticated, isFalse);
      expect(h.session.currentUser, isNull);
      expect(h.session.status, SessionStatus.suppressed);
      expect(h.session.isLoading, isFalse);
      expect(h.session.errorMessage, contains('credentials remain'));

      expect(h.storage.access, isNull);
      expect(h.storage.refresh, _refreshA);
      expect(h.storage.marker, isTrue);
      expect(h.tokens.activeTokens, isNull);
      expect(h.storage.clearCalls, 1);

      // A new coordinator models loss of in-memory suppression state.
      final restartedTokens = SessionTokenCoordinator(h.storage);
      addTearDown(restartedTokens.dispose);

      final saved = await restartedTokens.readSavedSession(
        restartedTokens.beginLifecycle(),
      );

      expect(saved.restorationSuppressed, isTrue);
      expect(saved.accessToken, isNull);
      expect(saved.refreshToken, isNull);
    });

    test('unreadable cleanup verification produces storage recovery', () async {
      final h = _Harness();
      await h.loginA();

      h.refreshStatus = 401;
      h.storage.failReadsAfterClear = true;

      await expectLater(h.renew(), _apiFailure(401));

      _expectStorageRecovery(h);
      expect(h.storage.clearCalls, 1);
      expect(h.storage.marker, isTrue);
      expect(h.session.status, isNot(SessionStatus.signedOut));
    });

    test('deletion error is not reported as successful cleanup', () async {
      final h = _Harness();
      await h.loginA();

      h.refreshStatus = 401;
      h.storage.throwAfterClear = true;

      await expectLater(h.renew(), _apiFailure(401));

      _expectStorageRecovery(h);
      expect(h.storage.clearCalls, 1);

      // Even if this fake deleted both values before throwing,
      // the coordinator conservatively reports a storage failure.
      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);
      expect(h.storage.marker, isTrue);
    });

    for (final failedWrite in ['access', 'refresh']) {
      test(
        '$failedWrite commit failure suppresses rather than deleting credentials',
        () async {
          final h = _Harness();
          await h.loginA();

          final version = h.tokens.version;

          if (failedWrite == 'access') {
            h.storage.failNextAccessWrite = true;
          } else {
            h.storage.failNextRefreshWrite = true;
          }

          await expectLater(h.renew(), throwsA(isA<SessionStorageException>()));

          _expectStorageRecovery(h);

          expect(h.tokens.version, version + 1);
          expect(h.storage.clearCalls, 0);
          expect(h.storage.marker, isTrue);
          expect(h.storage.refresh, _refreshA);

          if (failedWrite == 'access') {
            expect(h.storage.access, _oldAccess);
          } else {
            // Interrupted pair replacement: candidate access was
            // written, but no pair was accepted or exposed.
            expect(h.storage.access, _newAccess);
          }

          expect(h.tokens.activeTokens, isNull);
          expect(h.session.errorMessage, contains('not been cleared'));
        },
      );
    }

    test('marker write failure leaves safe UI without claiming durable suppression', () async {
      final h = _Harness();
      await h.loginA();

      h.storage.failMarkerWrites = true;

      await expectLater(h.renew(), throwsA(isA<SessionStorageException>()));

      _expectStorageRecovery(h);

      expect(h.storage.clearCalls, 0);
      expect(h.storage.access, _oldAccess);
      expect(h.storage.refresh, _refreshA);

      // The native marker write failed. Do not pretend it succeeded.
      expect(h.storage.marker, isFalse);
      expect(h.session.errorMessage, contains('could not be confirmed'));
    });

    for (final boundary in ['refresh', 'identity', 'access-write']) {
      test(
        'renewal paused at $boundary cannot overwrite a newer Login',
        () async {
          final h = _Harness();
          await h.loginA();

          final oldVersion = h.tokens.version;
          final pause = _Gate();

          if (boundary == 'refresh') {
            h.refreshGate = pause;
          } else if (boundary == 'identity') {
            h.identityGate = pause;
          } else {
            h.storage.pauseAccessWrite = pause;
          }

          final oldOutcome = expectLater(
            h.renew(),
            throwsA(isA<ObsoleteSessionOperation>()),
          );

          await pause.reached;

          // A real newer Login, not direct injection of controller state.
          final newLogin = h.loginB();

          if (boundary != 'access-write') {
            await newLogin;
          }

          // At the storage boundary, the new Login waits for the old
          // native write to finish and release the coordinator queue.
          pause.finish();

          await oldOutcome;
          await newLogin;

          expect(h.tokens.version, greaterThan(oldVersion));
          expect(h.session.isAuthenticated, isTrue);
          expect(h.session.currentUser?.id, 2);
          expect(h.session.currentUser?.role, 'provider');
          expect(h.session.isLoading, isFalse);

          expect(h.storage.access, _accessB);
          expect(h.storage.refresh, _refreshB);
          expect(h.storage.marker, isFalse);
          expect(h.tokens.activeTokens?.accessToken, _accessB);
          expect(h.storage.clearCalls, 0);
        },
      );
    }

    test('late old-session 401 cannot clean up a newer account', () async {
      final h = _Harness();
      await h.loginA();

      final pause = _Gate();
      h.refreshGate = pause;
      h.refreshStatus = 401;

      final oldOutcome = expectLater(
        h.renew(),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      await pause.reached;
      await h.loginB();

      pause.finish();
      await oldOutcome;

      expect(h.session.isAuthenticated, isTrue);
      expect(h.session.currentUser?.id, 2);
      expect(h.storage.access, _accessB);
      expect(h.storage.refresh, _refreshB);
      expect(h.storage.clearCalls, 0);
    });

    test(
      'old cleanup cannot delete credentials from a queued newer Login',
      () async {
        final h = _Harness();
        await h.loginA();

        final cleanup = _Gate();
        h.refreshStatus = 401;
        h.storage.pauseClear = cleanup;

        final oldOutcome = expectLater(
          h.renew(),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        await cleanup.reached;

        expect(h.session.status, SessionStatus.checking);
        expect(h.session.isAuthenticated, isFalse);

        // Explicitly abandon the old recovery attempt before Login.
        h.session.showLogin();

        final newLogin = h.loginB();

        cleanup.finish();

        await oldOutcome;
        await newLogin;

        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.currentUser?.id, 2);
        expect(h.session.isLoading, isFalse);
        expect(h.storage.access, _accessB);
        expect(h.storage.refresh, _refreshB);
        expect(h.storage.marker, isFalse);
        expect(h.storage.clearCalls, 1);
      },
    );

    test('pending renewal cannot restore credentials after confirmed password reset', () async {
      final h = _Harness();
      await h.loginA();

      final pause = _Gate();
      h.refreshGate = pause;

      final oldOutcome = expectLater(
        h.renew(),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      await pause.reached;

      final resetResult = await h.auth.confirmPasswordReset(
        uid: 'fixture-uid',
        token: 'fixture-reset-label',
        newPassword: 'fictional-reset-input',
        newPasswordConfirm: 'fictional-reset-input',
      );

      expect(resetResult, isA<PasswordResetResult>());
      expect(resetResult.localTokensCleared, isTrue);
      expect(h.session.isAuthenticated, isFalse);
      expect(h.session.currentUser, isNull);
      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);
      expect(h.storage.marker, isTrue);

      pause.finish();
      await oldOutcome;

      expect(h.session.isAuthenticated, isFalse);
      expect(h.tokens.activeTokens, isNull);
      expect(h.storage.access, isNull);
      expect(h.storage.refresh, isNull);
      expect(h.storage.accessWriteAttempts, isNot(contains(_newAccess)));

      final resets = h.callsAt(ApiConfig.passwordResetConfirmEndpoint);
      expect(resets.length, 1);
      expect(resets.single.authorizationValues, isEmpty);
    });

    test('disposed controller cannot publish a late renewal result', () async {
      final h = _Harness();
      await h.loginA();

      final pause = _Gate();
      h.identityGate = pause;

      var notifications = 0;
      h.session.addListener(() => notifications++);

      final outcome = expectLater(
        h.renew(),
        throwsA(isA<ObsoleteSessionOperation>()),
      );

      await pause.reached;

      final notificationsBeforeDispose = notifications;
      h.disposeController();

      pause.finish();
      await outcome;

      expect(notifications, notificationsBeforeDispose);

      // Disposal is not Logout: this test deliberately does not
      // assert that disposal deletes or invalidates stored tokens.
      expect(h.storage.clearCalls, 0);
    });

    test(
      'missing authentication and wrong lifecycle reject without refresh',
      () async {
        final h = _Harness();

        await expectLater(h.renew(), throwsA(isA<ObsoleteSessionOperation>()));

        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);

        await h.loginA();

        await expectLater(
          h.session.renewAuthenticatedSession(version: h.tokens.version - 1),
          throwsA(isA<ObsoleteSessionOperation>()),
        );

        expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.storage.clearCalls, 0);
      },
    );
  });
}
