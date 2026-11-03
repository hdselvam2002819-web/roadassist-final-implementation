import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/main.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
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
  int validationCalls = 0;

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
    expect(find.text('Login successful'), findsNothing);

    pause.complete();

    await restoration;
    await tester.pump();

    expect(find.text('Login successful'), findsOneWidget);
    expect(find.text('Welcome, fictional_driver'), findsOneWidget);
    expect(find.text('Role: Driver'), findsOneWidget);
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
      expect(find.text('Login successful'), findsNothing);
      expect(session.isAuthenticated, isFalse);

      api.validationFailure = null;

      await tester.tap(find.text('Retry Session Check'));
      await tester.pumpAndSettle();

      expect(find.text('Login successful'), findsOneWidget);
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
    expect(find.text('Login successful'), findsNothing);
    expect(api.validationCalls, 0);

    await tester.tap(find.text('Use Login Instead'));
    await tester.pump();

    expect(find.byType(LoginScreen), findsOneWidget);
    expect(session.isAuthenticated, isFalse);
    expect(api.validationCalls, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });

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
