import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/screens/auth/email_verification_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';
import 'package:roadassist_mobile/screens/auth/forgot_password_screen.dart';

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

  testWidgets(
    'forgot password opens with empty login fields and returns to same login',
    (tester) async {
      await tester.pumpWidget(buildLoginScreen());

      expect(find.text('Forgot password?'), findsOneWidget);

      final originalLoginState = tester.state(find.byType(LoginScreen));

      final forgotButton = find.byKey(
        const Key('login_forgot_password_button'),
      );

      await tester.ensureVisible(forgotButton);
      await tester.tap(forgotButton);
      await tester.pumpAndSettle();

      expect(find.byType(ForgotPasswordScreen), findsOneWidget);

      final emailField = tester.widget<TextFormField>(
        find.byKey(const Key('forgot_password_email_field')),
      );

      expect(emailField.controller!.text, isEmpty);

      expect(find.text('Please enter your password.'), findsNothing);

      final backButton = find.byKey(const Key('forgot_password_back_button'));

      await tester.ensureVisible(backButton);
      await tester.tap(backButton);
      await tester.pumpAndSettle();

      expect(find.byType(ForgotPasswordScreen), findsNothing);

      expect(find.byType(LoginScreen), findsOneWidget);

      expect(tester.state(find.byType(LoginScreen)), same(originalLoginState));
    },
  );

  for (final enteredEmail in ['  driver@example.com  ', 'name@.test']) {
    testWidgets('forgot password prefills login email: $enteredEmail', (
      tester,
    ) async {
      await tester.pumpWidget(buildLoginScreen());

      await tester.enterText(find.byType(TextFormField).first, enteredEmail);

      final forgotButton = find.byKey(
        const Key('login_forgot_password_button'),
      );

      await tester.ensureVisible(forgotButton);
      await tester.tap(forgotButton);
      await tester.pumpAndSettle();

      expect(find.byType(ForgotPasswordScreen), findsOneWidget);

      final emailField = tester.widget<TextFormField>(
        find.byKey(const Key('forgot_password_email_field')),
      );

      expect(emailField.controller!.text, enteredEmail.trim());

      expect(find.text('Please enter your password.'), findsNothing);
    });
  }
}
