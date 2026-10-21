import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/auth/register_screen.dart';

void main() {
  Widget buildRegistrationScreen() {
    return const MaterialApp(
      home: RegisterScreen(),
    );
  }

  testWidgets(
    'registration screen shows only public roles',
    (tester) async {
      await tester.pumpWidget(
        buildRegistrationScreen(),
      );

      expect(find.text('Driver'), findsOneWidget);
      expect(
        find.text('Service Provider'),
        findsOneWidget,
      );
      expect(find.text('Admin'), findsNothing);
      expect(
        find.text('Administrator'),
        findsNothing,
      );
    },
  );

  testWidgets(
    'empty registration form shows required errors',
    (tester) async {
      await tester.pumpWidget(
        buildRegistrationScreen(),
      );

      final submitButton = find.byKey(
        const Key('registration_submit_button'),
      );

      await tester.ensureVisible(submitButton);
      await tester.tap(submitButton);
      await tester.pump();

      expect(
        find.text('Please enter a username.'),
        findsOneWidget,
      );
      expect(
        find.text('Please enter your email address.'),
        findsOneWidget,
      );
      expect(
        find.text('Please enter your phone number.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Please choose how you will use RoadAssist.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Please enter a password.'),
        findsOneWidget,
      );
      expect(
        find.text('Please confirm your password.'),
        findsOneWidget,
      );
    },
  );
}