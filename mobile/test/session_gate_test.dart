import 'dart:async';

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
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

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

class _TestApiClient extends ApiClient {
  _TestApiClient(super.storage);

  Completer<void>? validationPause;
  ApiException? validationFailure;
  ApiException? refreshFailure;
  int validationCalls = 0;
  int refreshCalls = 0;

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    if (path != ApiConfig.tokenRefreshEndpoint) {
      throw StateError('Unexpected POST in SessionGate test.');
    }

    refreshCalls++;

    final failure = refreshFailure;

    if (failure == null) {
      throw StateError('A refresh response was not configured for this test.');
    }

    throw failure;
  }

  @override
  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) async {
    validationCalls++;

    final pause = validationPause;
    if (pause != null) {
      await pause.future;
    }

    final failure = validationFailure;
    if (failure != null) {
      throw failure;
    }

    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: {
        'id': 1,
        'username': 'fictional_driver',
        'email': 'driver@example.test',
        'role': 'driver',
        'phone_number': '0000000000',
        'is_email_verified': true,
        'profile_image': null,
      },
    );
  }
}

Widget _buildGate(AuthService authService, SessionController session) {
  return MultiProvider(
    providers: [
      Provider<AuthService>.value(value: authService),
      ChangeNotifierProvider<SessionController>.value(value: session),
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

void main() {
  testWidgets('loading screen remains visible until identity is validated', (
    tester,
  ) async {
    final storage = _MemoryStorage()
      ..access = 'valid-access'
      ..refresh = 'valid-refresh';

    final pause = Completer<void>();

    final api = _TestApiClient(storage)..validationPause = pause;

    final auth = AuthService(api, storage);
    final session = SessionController(auth);

    final restoration = session.restoreSession();

    await tester.pumpWidget(_buildGate(auth, session));
    await tester.pump();

    expect(find.byType(StartupScreen), findsOneWidget);
    expect(find.text('Checking saved session...'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
    _expectNoAuthenticatedContent();

    pause.complete();

    await restoration;
    await tester.pump();

    _expectDriverDestination();
    expect(find.text('Welcome, fictional_driver'), findsOneWidget);
    expect(find.byType(StartupScreen), findsNothing);
    expect(api.validationCalls, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });

  testWidgets('missing saved credentials display Login', (tester) async {
    final storage = _MemoryStorage();
    final api = _TestApiClient(storage);
    final auth = AuthService(api, storage);
    final session = SessionController(auth);

    final restoration = session.restoreSession();

    await tester.pumpWidget(_buildGate(auth, session));
    await restoration;
    await tester.pump();

    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(StartupScreen), findsNothing);
    _expectNoAuthenticatedContent();
    expect(session.isAuthenticated, isFalse);
    expect(api.validationCalls, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });

  testWidgets(
    'temporary failure displays recovery and retry restores session',
    (tester) async {
      final storage = _MemoryStorage()
        ..access = 'valid-access'
        ..refresh = 'valid-refresh';

      final api = _TestApiClient(storage)
        ..validationFailure = const ApiException(
          'Simulated connection failure.',
        );

      final auth = AuthService(api, storage);
      final session = SessionController(auth);

      final restoration = session.restoreSession();

      await tester.pumpWidget(_buildGate(auth, session));
      await restoration;
      await tester.pump();

      expect(find.byType(StartupScreen), findsOneWidget);
      expect(find.text('Retry Session Check'), findsOneWidget);
      expect(find.text('Use Login Instead'), findsOneWidget);
      _expectNoAuthenticatedContent();
      expect(session.isAuthenticated, isFalse);

      api.validationFailure = null;

      await tester.tap(find.text('Retry Session Check'));
      await tester.pumpAndSettle();

      _expectDriverDestination();
      expect(session.isAuthenticated, isTrue);
      expect(api.validationCalls, 2);

      await tester.pumpWidget(const SizedBox.shrink());
      session.dispose();
    },
  );

  testWidgets('suppressed credentials cannot retry automatically', (
    tester,
  ) async {
    final storage = _MemoryStorage()
      ..marker = true
      ..access = 'blocked-access'
      ..refresh = 'blocked-refresh';

    final api = _TestApiClient(storage);
    final auth = AuthService(api, storage);
    final session = SessionController(auth);

    final restoration = session.restoreSession();

    await tester.pumpWidget(_buildGate(auth, session));
    await restoration;
    await tester.pump();

    expect(find.byType(StartupScreen), findsOneWidget);
    expect(find.text('Retry Session Check'), findsNothing);
    expect(find.text('Use Login Instead'), findsOneWidget);
    _expectNoAuthenticatedContent();
    expect(api.validationCalls, 0);

    await tester.tap(find.text('Use Login Instead'));
    await tester.pump();

    expect(find.byType(LoginScreen), findsOneWidget);
    _expectNoAuthenticatedContent();
    expect(session.isAuthenticated, isFalse);
    expect(api.validationCalls, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });

  testWidgets(
    'rejected saved access and refresh show Login without role content',
    (tester) async {
      final storage = _MemoryStorage()
        ..access = 'rejected-access'
        ..refresh = 'rejected-refresh';

      final api = _TestApiClient(storage)
        ..validationFailure = const ApiException(
          'Simulated access rejection.',
          statusCode: 401,
        )
        ..refreshFailure = const ApiException(
          'Simulated refresh rejection.',
          statusCode: 401,
        );

      final auth = AuthService(api, storage);
      final session = SessionController(auth);

      try {
        final restoration = session.restoreSession();
        final restorationVersion = api.sessionTokens.version;

        await tester.pumpWidget(_buildGate(auth, session));
        await restoration;
        await tester.pump();

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(StartupScreen), findsNothing);
        _expectNoAuthenticatedContent();

        expect(session.status, SessionStatus.signedOut);
        expect(session.isAuthenticated, isFalse);
        expect(session.currentUser, isNull);
        expect(session.isLoading, isFalse);

        expect(api.validationCalls, 1);
        expect(api.refreshCalls, 1);
        expect(api.sessionTokens.version, restorationVersion);

        expect(storage.access, isNull);
        expect(storage.refresh, isNull);
        expect(storage.marker, isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        session.dispose();
      }
    },
  );

  testWidgets('StartupScreen only shows the actions supplied to it', (
    tester,
  ) async {
    var retryCount = 0;
    var loginCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: StartupScreen(
          message: 'A simulated session error occurred.',
          onRetry: () => retryCount++,
          onUseLogin: () => loginCount++,
        ),
      ),
    );

    expect(find.text('A simulated session error occurred.'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.tap(find.text('Retry Session Check'));
    await tester.pump();

    await tester.tap(find.text('Use Login Instead'));
    await tester.pump();

    expect(retryCount, 1);
    expect(loginCount, 1);
  });
}
