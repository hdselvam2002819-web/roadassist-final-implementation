import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/screens/auth/forgot_password_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/screens/auth/reset_password_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

const _success = PasswordResetResult(
  message: 'Password reset successful. Log in using the new password.',
  localTokensCleared: true,
);

class _TestAuthService extends AuthService {
  _TestAuthService()
    : super(
        ApiClient(const TokenStorageService()),
        const TokenStorageService(),
      );

  int confirmations = 0;
  int emailRequests = 0;
  int cleanupRetries = 0;

  ApiException? failure;
  Completer<PasswordResetResult>? pending;
  PasswordResetResult result = _success;
  bool cleanupSucceeds = true;

  @override
  Future<String> requestPasswordReset({required String email}) async {
    emailRequests++;
    return 'If an account exists for this email, '
        'password-reset instructions have been sent.';
  }

  @override
  Future<PasswordResetResult> confirmPasswordReset({
    required String uid,
    required String token,
    required String newPassword,
    required String newPasswordConfirm,
  }) async {
    confirmations++;

    final error = failure;

    if (error != null) {
      throw error;
    }

    final operation = pending;

    if (operation != null) {
      return operation.future;
    }

    return result;
  }

  @override
  Future<bool> retryPasswordResetTokenCleanup() async {
    cleanupRetries++;
    return cleanupSucceeds;
  }
}

Finder _field(String name) => find.byKey(Key('reset_${name}_field'));

TextField _input(WidgetTester tester, String name) {
  return tester.widget<TextField>(
    find.descendant(of: _field(name), matching: find.byType(TextField)),
  );
}

Future<void> _fillForm(WidgetTester tester) async {
  const values = {
    'uid': 'fictional-uid',
    'token': 'fictional-token',
    'new_password': 'fictional-passphrase',
    'new_password_confirm': 'fictional-passphrase',
  };

  for (final entry in values.entries) {
    await tester.ensureVisible(_field(entry.key));
    await tester.enterText(_field(entry.key), entry.value);
    await tester.pump();
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  final button = find.byKey(Key(key));
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Widget _resetApp(_TestAuthService service) {
  return Provider<AuthService>.value(
    value: service,
    child: const MaterialApp(home: ResetPasswordScreen()),
  );
}

Widget _loginApp(_TestAuthService service, SessionController session) {
  return MultiProvider(
    providers: [
      Provider<AuthService>.value(value: service),
      ChangeNotifierProvider<SessionController>(create: (_) => session),
    ],
    child: const MaterialApp(home: LoginScreen()),
  );
}

void main() {
  testWidgets('opening reset does not submit and sensitive inputs are hidden', (
    tester,
  ) async {
    final service = _TestAuthService();

    await tester.pumpWidget(_resetApp(service));

    expect(service.confirmations, 0);

    for (final name in ['token', 'new_password', 'new_password_confirm']) {
      expect(_input(tester, name).obscureText, isTrue);
    }
  });

  testWidgets('reset requires all four fields', (tester) async {
    final service = _TestAuthService();

    await tester.pumpWidget(_resetApp(service));
    await _tap(tester, 'reset_submit_button');

    expect(
      find.text('Please enter the UID from your reset email.'),
      findsOneWidget,
    );
    expect(find.text('Please enter the reset token.'), findsOneWidget);
    expect(find.text('Please enter a new password.'), findsOneWidget);
    expect(find.text('Please confirm your new password.'), findsOneWidget);
    expect(service.confirmations, 0);
  });

  testWidgets('short password is rejected locally', (tester) async {
    final service = _TestAuthService();

    await tester.pumpWidget(_resetApp(service));
    await _fillForm(tester);

    await tester.ensureVisible(_field('new_password'));
    await tester.enterText(_field('new_password'), 'short');
    await tester.ensureVisible(_field('new_password_confirm'));
    await tester.enterText(_field('new_password_confirm'), 'short');

    await _tap(tester, 'reset_submit_button');

    expect(
      find.text('Password must contain at least 8 characters.'),
      findsOneWidget,
    );
    expect(service.confirmations, 0);
  });

  testWidgets('password mismatch is rejected locally', (tester) async {
    final service = _TestAuthService();

    await tester.pumpWidget(_resetApp(service));
    await _fillForm(tester);

    await tester.enterText(
      _field('new_password_confirm'),
      'different-fictional-passphrase',
    );

    await _tap(tester, 'reset_submit_button');

    expect(find.text('Passwords do not match.'), findsOneWidget);
    expect(service.confirmations, 0);
  });

  testWidgets(
    'submission hides inputs, blocks duplicates and clears on success',
    (tester) async {
      final service = _TestAuthService()
        ..pending = Completer<PasswordResetResult>();

      await tester.pumpWidget(_resetApp(service));
      await _fillForm(tester);

      final controllers = [
        for (final name in [
          'uid',
          'token',
          'new_password',
          'new_password_confirm',
        ])
          _input(tester, name).controller!,
      ];

      for (final name in ['token', 'new_password', 'new_password_confirm']) {
        final toggle = find.byKey(Key('reset_${name}_visibility'));
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pump();

        expect(_input(tester, name).obscureText, isFalse);
      }

      final button = find.byKey(const Key('reset_submit_button'));
      await tester.ensureVisible(button);

      final submit = tester.widget<FilledButton>(button).onPressed!;

      await tester.tap(button);
      await tester.pump();

      expect(service.confirmations, 1);

      for (final name in ['token', 'new_password', 'new_password_confirm']) {
        expect(_input(tester, name).obscureText, isTrue);
        expect(_input(tester, name).enabled, isFalse);
      }

      submit();
      await tester.pump();

      expect(service.confirmations, 1);
      expect(tester.widget<FilledButton>(button).onPressed, isNull);

      service.pending!.complete(_success);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reset_success_state')), findsOneWidget);
      expect(find.byKey(const Key('reset_submit_button')), findsNothing);
      expect(find.byKey(const Key('reset_cleanup_exit_button')), findsNothing);

      for (final controller in controllers) {
        expect(controller.text, isEmpty);
      }
    },
  );

  testWidgets('HTTP 400 preserves entries and permits correction', (
    tester,
  ) async {
    final service = _TestAuthService()
      ..failure = const ApiException(
        'Invalid or expired password-reset information.',
        statusCode: 400,
      );

    await tester.pumpWidget(_resetApp(service));
    await _fillForm(tester);
    await _tap(tester, 'reset_submit_button');

    expect(
      find.text('Invalid or expired password-reset information.'),
      findsOneWidget,
    );

    for (final name in [
      'uid',
      'token',
      'new_password',
      'new_password_confirm',
    ]) {
      expect(_input(tester, name).controller!.text, isNotEmpty);
      expect(_input(tester, name).enabled, isTrue);
    }

    service.failure = null;

    await tester.ensureVisible(_field('token'));
    await tester.enterText(_field('token'), 'corrected-fictional-token');
    await _tap(tester, 'reset_submit_button');

    expect(service.confirmations, 2);
    expect(find.byKey(const Key('reset_success_state')), findsOneWidget);
  });

  testWidgets('backend password error appears on its field', (tester) async {
    final service = _TestAuthService()
      ..failure = const ApiException(
        'Choose a less common password.',
        statusCode: 400,
        fieldErrors: {
          'new_password': ['Choose a less common password.'],
        },
      );

    await tester.pumpWidget(_resetApp(service));
    await _fillForm(tester);
    await _tap(tester, 'reset_submit_button');

    expect(find.text('Choose a less common password.'), findsOneWidget);
    expect(find.byKey(const Key('reset_success_state')), findsNothing);
  });

  testWidgets('uncertain result stops resubmission without clearing inputs', (
    tester,
  ) async {
    final service = _TestAuthService()
      ..failure = const ApiException('The request timed out.');

    await tester.pumpWidget(_resetApp(service));
    await _fillForm(tester);
    await _tap(tester, 'reset_submit_button');

    expect(service.confirmations, 1);
    expect(
      find.textContaining('whether your password changed'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('reset_success_state')), findsNothing);

    final button = find.byKey(const Key('reset_submit_button'));
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    expect(_input(tester, 'new_password').controller!.text, isNotEmpty);
  });

  testWidgets(
    'cleanup failure remains reset success and retries cleanup only',
    (tester) async {
      final service = _TestAuthService()
        ..result = const PasswordResetResult(
          message: 'Password reset successful. Log in using the new password.',
          localTokensCleared: false,
        );

      await tester.pumpWidget(_resetApp(service));
      await _fillForm(tester);
      await _tap(tester, 'reset_submit_button');

      expect(find.byKey(const Key('reset_success_state')), findsOneWidget);
      expect(find.byKey(const Key('reset_cleanup_warning')), findsOneWidget);

      final continueButton = find.byKey(const Key('reset_continue_button'));

      expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);

      await _tap(tester, 'reset_cleanup_retry_button');

      expect(service.confirmations, 1);
      expect(service.cleanupRetries, 1);
      expect(find.byKey(const Key('reset_cleanup_warning')), findsNothing);
      expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
    },
  );

  testWidgets(
    'cleanup failure allows returning to the original Login without retry',
    (tester) async {
      final service = _TestAuthService()
        ..result = const PasswordResetResult(
          message: 'Password reset successful. Log in using the new password.',
          localTokensCleared: false,
        );

      final session = SessionController(service);

      await tester.pumpWidget(_loginApp(service, session));

      final originalLogin = tester.state(find.byType(LoginScreen));

      await _tap(tester, 'login_forgot_password_button');
      await _tap(tester, 'forgot_password_existing_details_button');

      await _fillForm(tester);
      await _tap(tester, 'reset_submit_button');

      expect(find.byKey(const Key('reset_cleanup_warning')), findsOneWidget);

      expect(
        find.byKey(const Key('reset_cleanup_exit_button')),
        findsOneWidget,
      );

      expect(service.confirmations, 1);
      expect(service.cleanupRetries, 0);

      await _tap(tester, 'reset_cleanup_exit_button');

      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(ResetPasswordScreen), findsNothing);
      expect(find.byType(ForgotPasswordScreen), findsNothing);

      expect(tester.state(find.byType(LoginScreen)), same(originalLogin));

      expect(session.isAuthenticated, isFalse);
      expect(service.confirmations, 1);
      expect(service.cleanupRetries, 0);
    },
  );

  testWidgets('Enter Reset Details opens reset after explicit email request', (
    tester,
  ) async {
    final service = _TestAuthService();

    await tester.pumpWidget(
      Provider<AuthService>.value(
        value: service,
        child: const MaterialApp(home: ForgotPasswordScreen()),
      ),
    );

    await tester.enterText(
      find.byKey(const Key('forgot_password_email_field')),
      'driver@example.com',
    );

    await _tap(tester, 'forgot_password_submit_button');
    await _tap(tester, 'forgot_password_enter_reset_button');

    expect(find.byType(ResetPasswordScreen), findsOneWidget);
    expect(service.emailRequests, 1);
    expect(service.confirmations, 0);
  });

  testWidgets('existing details flow returns success to original Login', (
    tester,
  ) async {
    final service = _TestAuthService();
    final session = SessionController(service);

    await tester.pumpWidget(_loginApp(service, session));

    final originalLogin = tester.state(find.byType(LoginScreen));

    await tester.enterText(
      find.byType(TextFormField).at(0),
      'driver@example.com',
    );
    await tester.enterText(
      find.byType(TextFormField).at(1),
      'fictional-old-passphrase',
    );
    await tester.tap(find.byTooltip('Show password'));
    await tester.pump();

    await _tap(tester, 'login_forgot_password_button');
    await _tap(tester, 'forgot_password_existing_details_button');

    expect(service.emailRequests, 0);
    expect(service.confirmations, 0);

    await _fillForm(tester);
    await _tap(tester, 'reset_submit_button');
    await _tap(tester, 'reset_continue_button');

    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(ResetPasswordScreen), findsNothing);
    expect(find.byType(ForgotPasswordScreen), findsNothing);
    expect(tester.state(find.byType(LoginScreen)), same(originalLogin));

    final loginFields = tester
        .widgetList<TextField>(find.byType(TextField))
        .toList();

    expect(loginFields[0].controller!.text, 'driver@example.com');
    expect(loginFields[1].controller!.text, isEmpty);
    expect(loginFields[1].obscureText, isTrue);

    expect(session.isAuthenticated, isFalse);
    expect(session.errorMessage, isNull);
    expect(service.confirmations, 1);
  });
}
