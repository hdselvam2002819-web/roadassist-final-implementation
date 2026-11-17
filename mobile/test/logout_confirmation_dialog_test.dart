import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/shared/logout_confirmation_dialog.dart';

void main() {
  Future<void> showDialogFromTestApp(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                key: const Key('show_logout_confirmation'),
                onPressed: () async {
                  final accepted = await showLogoutConfirmationDialog(context);
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Accepted: $accepted')),
                  );
                },
                child: const Text('Ask to log out'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('show_logout_confirmation')));
    await tester.pumpAndSettle();
  }

  testWidgets('No, stay closes the dialog and reports false', (tester) async {
    await showDialogFromTestApp(tester);
    expect(find.byKey(const Key('logout_confirmation_dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('logout_cancel_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('logout_confirmation_dialog')), findsNothing);
    expect(find.text('Accepted: false'), findsOneWidget);
  });

  testWidgets('Yes, log out closes the dialog and reports true', (
    tester,
  ) async {
    await showDialogFromTestApp(tester);

    await tester.tap(find.byKey(const Key('logout_confirm_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('logout_confirmation_dialog')), findsNothing);
    expect(find.text('Accepted: true'), findsOneWidget);
  });

  testWidgets('Tapping outside does not confirm or dismiss', (tester) async {
    await showDialogFromTestApp(tester);

    // The dimmed modal barrier is outside the dialog.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('logout_confirmation_dialog')), findsOneWidget);
    expect(find.textContaining('Accepted:'), findsNothing);
  });
}
