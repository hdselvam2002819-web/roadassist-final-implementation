import 'package:flutter/material.dart';

/// Asks for confirmation without mutating authentication state.
///
/// The caller must re-check its original account scope before starting the
/// existing secure logout flow. Dismissal/back navigation counts as No.
Future<bool> showLogoutConfirmationDialog(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      key: const Key('logout_confirmation_dialog'),
      title: const Text('Log out?'),
      content: const Text(
        'Are you sure you want to log out? '
        'Any unsaved changes may be lost.',
      ),
      actions: [
        TextButton(
          key: const Key('logout_cancel_button'),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('No, stay'),
        ),
        FilledButton(
          key: const Key('logout_confirm_button'),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Yes, log out'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}
