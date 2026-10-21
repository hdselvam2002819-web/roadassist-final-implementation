import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/screens/auth/email_verification_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

void main() {
  Widget buildLoginScreen() {
    const tokenStorage = TokenStorageService();
    final apiClient = ApiClient(tokenStorage);
    final authService = AuthService(apiClient, tokenStorage);

    return MultiProvider(
      providers: [
        Provider<AuthService>.value(value: authService),
        ChangeNotifierProvider<SessionController>(
          create: (_) => SessionController(authService),
        ),
      ],
      child: const MaterialApp(home: LoginScreen()),
    );
  }

  testWidgets('login screen shows verification recovery action', (
    tester,
  ) async {
    await tester.pumpWidget(buildLoginScreen());

    expect(
      find.byKey(const Key('login_verification_recovery_button')),
      findsOneWidget,
    );

    expect(find.text('Need to verify your email?'), findsOneWidget);
  });

  testWidgets('empty email does not open verification recovery', (
    tester,
  ) async {
    await tester.pumpWidget(buildLoginScreen());

    final recoveryButton = find.byKey(
      const Key('login_verification_recovery_button'),
    );

    await tester.ensureVisible(recoveryButton);
    await tester.tap(recoveryButton);
    await tester.pump();

    expect(find.text('Please enter your email address.'), findsOneWidget);

    expect(find.byType(EmailVerificationScreen), findsNothing);
  });

  testWidgets('malformed email does not open verification recovery', (
    tester,
  ) async {
    await tester.pumpWidget(buildLoginScreen());

    await tester.enterText(find.byType(TextFormField).first, 'name@.test');

    final recoveryButton = find.byKey(
      const Key('login_verification_recovery_button'),
    );

    await tester.ensureVisible(recoveryButton);
    await tester.tap(recoveryButton);
    await tester.pump();

    expect(find.text('Please enter a valid email address.'), findsOneWidget);

    expect(find.byType(EmailVerificationScreen), findsNothing);

    expect(find.text('Please enter your password.'), findsNothing);
  });

  testWidgets('valid email opens verification recovery', (tester) async {
    await tester.pumpWidget(buildLoginScreen());

    await tester.enterText(
      find.byType(TextFormField).first,
      'unverified@example.com',
    );

    final recoveryButton = find.byKey(
      const Key('login_verification_recovery_button'),
    );

    await tester.ensureVisible(recoveryButton);
    await tester.tap(recoveryButton);
    await tester.pumpAndSettle();

    expect(find.byType(EmailVerificationScreen), findsOneWidget);

    expect(find.text('u*****@example.com'), findsOneWidget);

    final returnAction = find.text('Already verified? Sign In');

    await tester.ensureVisible(returnAction);
    await tester.tap(returnAction);
    await tester.pumpAndSettle();

    expect(find.byType(LoginScreen), findsOneWidget);

    expect(find.byType(EmailVerificationScreen), findsNothing);
  });
}
