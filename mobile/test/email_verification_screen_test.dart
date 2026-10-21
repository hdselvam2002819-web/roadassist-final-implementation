import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/auth/email_verification_screen.dart';

void main() {
  Widget buildVerificationScreen() {
    return const MaterialApp(
      home: EmailVerificationScreen(email: 'hashini@example.com'),
    );
  }

  testWidgets('verification screen displays a masked email', (tester) async {
    await tester.pumpWidget(buildVerificationScreen());

    expect(find.text('h*****@example.com'), findsOneWidget);

    expect(find.text('hashini@example.com'), findsNothing);
  });

  testWidgets('verification requires UID and token', (tester) async {
    await tester.pumpWidget(buildVerificationScreen());

    final verifyButton = find.byKey(const Key('verification_submit_button'));

    await tester.ensureVisible(verifyButton);
    await tester.tap(verifyButton);
    await tester.pump();

    expect(find.text('Please enter the UID from your email.'), findsOneWidget);

    expect(find.text('Please enter the verification token.'), findsOneWidget);
  });

  testWidgets('verification screen shows explicit resend action', (
    tester,
  ) async {
    await tester.pumpWidget(buildVerificationScreen());

    expect(find.byKey(const Key('verification_resend_button')), findsOneWidget);

    expect(find.text('Resend Verification Email'), findsOneWidget);
  });
}
