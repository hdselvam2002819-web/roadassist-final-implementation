import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/app_theme.dart';
import 'package:roadassist_mobile/screens/driver/driver_home_screen.dart';
import 'package:roadassist_mobile/widgets/role_header_chip.dart';

void main() {
  testWidgets('Driver welcome uses bold typography', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: const Scaffold(
        body: DriverHomeScreen(username: 'test_driver'),
      ),
    ));

    final welcome = tester.widget<Text>(
      find.byKey(const Key('driver_home_welcome')),
    );
    expect(welcome.data, 'Welcome, test_driver');
    expect(welcome.style?.fontWeight, FontWeight.w700);
  });

  testWidgets('read-only role chips show the correct identity', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            RoleHeaderChip.driver(),
            RoleHeaderChip.garage(),
          ],
        ),
      ),
    ));

    expect(find.byKey(const Key('role_header_chip_driver')), findsOneWidget);
    expect(find.byKey(const Key('role_header_chip_garage')), findsOneWidget);
    expect(find.text('Driver'), findsOneWidget);
    expect(find.text('Garage'), findsOneWidget);

    for (final role in ['driver', 'garage']) {
      final chip = tester.widget<Container>(
        find.byKey(Key('role_header_chip_$role')),
      );
      final decoration = chip.decoration! as BoxDecoration;
      expect(decoration.boxShadow, isNotEmpty);
    }
  });

  test('authenticated header keeps a gentle aqua gradient', () {
    final decoration = AppTheme.authenticatedHeaderDecoration;
    expect(decoration.gradient, isA<LinearGradient>());
  });
}
