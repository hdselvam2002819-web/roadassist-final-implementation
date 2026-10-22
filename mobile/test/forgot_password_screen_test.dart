import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/screens/auth/forgot_password_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

const _genericResetMessage =
    'If an account exists for this email, '
    'password-reset instructions have been sent.';

class _RecordingAuthService extends AuthService {
  _RecordingAuthService()
    : super(
        ApiClient(const TokenStorageService()),
        const TokenStorageService(),
      );

  final requestedEmails = <String>[];

  @override
  Future<String> requestPasswordReset({required String email}) async {
    requestedEmails.add(email);
    return _genericResetMessage;
  }
}

void main() {
  Widget buildForgotScreen(_RecordingAuthService authService) {
    return Provider<AuthService>.value(
      value: authService,
      child: const MaterialApp(home: ForgotPasswordScreen()),
    );
  }

  Future<void> tapSendButton(WidgetTester tester) async {
    final button = find.byKey(const Key('forgot_password_submit_button'));

    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  testWidgets('screen shows actions without automatically requesting email', (
    tester,
  ) async {
    final authService = _RecordingAuthService();

    await tester.pumpWidget(buildForgotScreen(authService));
    await tester.pumpAndSettle();

    expect(find.text('Forgot Password?'), findsOneWidget);

    expect(find.text('Send Reset Email'), findsOneWidget);

    expect(find.text('Back to Sign In'), findsOneWidget);

    expect(authService.requestedEmails, isEmpty);
  });

  testWidgets('empty email is rejected without calling the service', (
    tester,
  ) async {
    final authService = _RecordingAuthService();

    await tester.pumpWidget(buildForgotScreen(authService));

    await tapSendButton(tester);

    expect(find.text('Please enter your email address.'), findsOneWidget);

    expect(authService.requestedEmails, isEmpty);
  });

  testWidgets('malformed email is rejected without calling the service', (
    tester,
  ) async {
    final authService = _RecordingAuthService();

    await tester.pumpWidget(buildForgotScreen(authService));

    await tester.enterText(
      find.byKey(const Key('forgot_password_email_field')),
      'name@.test',
    );

    await tapSendButton(tester);

    expect(find.text('Please enter a valid email address.'), findsOneWidget);

    expect(authService.requestedEmails, isEmpty);
  });

  testWidgets(
    'valid email is trimmed and generic response clears when edited',
    (tester) async {
      final authService = _RecordingAuthService();

      await tester.pumpWidget(buildForgotScreen(authService));

      final emailField = find.byKey(const Key('forgot_password_email_field'));

      await tester.enterText(emailField, '  driver@example.com  ');

      await tapSendButton(tester);

      expect(authService.requestedEmails, ['driver@example.com']);

      expect(find.text(_genericResetMessage), findsOneWidget);

      expect(
        find.byKey(const Key('forgot_password_information_message')),
        findsOneWidget,
      );

      await tester.ensureVisible(emailField);
      await tester.enterText(emailField, 'provider@example.com');
      await tester.pump();

      expect(
        find.byKey(const Key('forgot_password_information_message')),
        findsNothing,
      );

      expect(authService.requestedEmails.length, 1);
    },
  );

  testWidgets('back action remains reachable on a short screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 420);

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final authService = _RecordingAuthService();

    await tester.pumpWidget(buildForgotScreen(authService));

    final backButton = find.byKey(const Key('forgot_password_back_button'));

    await tester.ensureVisible(backButton);
    await tester.pumpAndSettle();

    expect(backButton.hitTestable(), findsOneWidget);

    expect(authService.requestedEmails, isEmpty);
  });
}
