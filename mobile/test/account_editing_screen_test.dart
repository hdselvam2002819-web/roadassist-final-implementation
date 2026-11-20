import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/models/user_model.dart';
import 'package:roadassist_mobile/screens/shared/account_editing_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Purely fictional accounts and credentials. The test never calls a server.
const _driver = UserModel(
  id: 101,
  username: 'driver_fixture',
  email: 'old.driver@example.test',
  role: 'driver',
  phoneNumber: '0770000101',
  isEmailVerified: true,
);
const _provider = UserModel(
  id: 202,
  username: 'provider_fixture',
  email: 'old.provider@example.test',
  role: 'provider',
  phoneNumber: '0770000202',
  isEmailVerified: true,
);

const _changeSuccess =
    'Email changed successfully. Sign in with the new address.';

class _FakeAuthService extends AuthService {
  _FakeAuthService(TokenStorageService storage)
    : super(ApiClient(storage), storage);

  UserModel user = _driver;
  EditableAccountDetails details = const EditableAccountDetails(
    username: 'driver_fixture',
    phoneNumber: '0770000101',
  );

  int detailReads = 0;
  int edits = 0;
  int codeRequests = 0;
  int confirmations = 0;
  String? submittedUsername;
  String? submittedPhone;
  String? requestedEmail;
  String? requestedPassword;
  String? confirmedCode;
  Object? editFailure;
  Object? requestFailure;
  Object? confirmFailure;
  Completer<String>? pendingRequest;
  Completer<EditableAccountDetails>? pendingDetails;

  @override
  Future<UserModel> login({
    required String email,
    required String password,
    int? sessionVersion,
  }) async => user;

  @override
  Future<EditableAccountDetails> getEditableAccountDetails() async {
    detailReads++;
    final deferred = pendingDetails;
    if (deferred != null) return deferred.future;
    return details;
  }

  @override
  Future<EditableAccountDetails> updateEditableAccountDetails({
    required String username,
    required String phoneNumber,
  }) async {
    edits++;
    submittedUsername = username;
    submittedPhone = phoneNumber;
    if (editFailure != null) throw editFailure!;
    details = EditableAccountDetails(
      username: username,
      phoneNumber: phoneNumber,
    );
    return details;
  }

  @override
  Future<String> requestVerifiedEmailChange({
    required String newEmail,
    required String currentPassword,
  }) async {
    codeRequests++;
    requestedEmail = newEmail;
    requestedPassword = currentPassword;
    if (requestFailure != null) throw requestFailure!;
    final deferred = pendingRequest;
    if (deferred != null) return deferred.future;
    return 'Verification code sent.';
  }

  @override
  Future<String> confirmVerifiedEmailChange({required String code}) async {
    confirmations++;
    confirmedCode = code;
    if (confirmFailure != null) throw confirmFailure!;
    return _changeSuccess;
  }
}

// Obtain an authentic opaque ProfileAccountScope via the real login lifecycle.
// Only read/reload and logout are substituted to keep widget tests offline.
class _FakeSession extends SessionController {
  _FakeSession(super.auth);

  int reloads = 0;
  int logoutCalls = 0;
  bool allowReload = true;

  @override
  bool get canReloadProfile => allowReload && isAuthenticated;

  @override
  Future<bool> reloadProfile({required ProfileAccountScope scope}) async {
    reloads++;
    return allowReload && isProfileAccountScopeCurrent(scope);
  }

  @override
  Future<void> logout() {
    logoutCalls++;
    // Mimics successful, verified local cleanup. The existing controller's
    // actual cleanup and recovery cases are covered by its dedicated tests.
    showLogin();
    return Future<void>.value();
  }
}

// Minimal parent route: it asserts the editor's typed result and presents
// the same success feedback as the app's Profile route.
class _TestHome extends StatelessWidget {
  const _TestHome();

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    if (!session.isAuthenticated) {
      return const Scaffold(body: Center(child: Text('TEST_LOGIN_SCREEN')));
    }

    return Scaffold(
      body: Center(
        child: FilledButton(
          key: const Key('test_open_editor'),
          onPressed: () async {
            final scope = session.captureProfileAccountScope();
            if (scope == null) return;
            final result = await Navigator.of(context)
                .push<AccountEditingOutcome>(
                  MaterialPageRoute<AccountEditingOutcome>(
                    builder: (_) => AccountEditingScreen(scope: scope),
                  ),
                );
            if (!context.mounted ||
                !session.isProfileAccountScopeCurrent(scope)) {
              return;
            }
            if (result == AccountEditingOutcome.detailsSaved) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Account details updated successfully.'),
                ),
              );
            }
          },
          child: const Text('Open account editor'),
        ),
      ),
    );
  }
}

class _Harness {
  final storage = const TokenStorageService();
  late final _FakeAuthService auth = _FakeAuthService(storage);
  late final _FakeSession session = _FakeSession(auth);

  Future<void> mount(WidgetTester tester, {String role = 'driver'}) async {
    tester.view.physicalSize = const Size(900, 1900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    addTearDown(session.dispose);

    auth.user = role == 'provider' ? _provider : _driver;
    auth.details = EditableAccountDetails(
      username: auth.user.username,
      phoneNumber: auth.user.phoneNumber,
    );

    expect(
      await session.login(
        email: auth.user.email,
        password: 'fictional-password',
      ),
      isTrue,
    );
    expect(session.captureProfileAccountScope(), isNotNull);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<AuthService>.value(value: auth),
          ChangeNotifierProvider<SessionController>.value(value: session),
        ],
        child: const MaterialApp(home: _TestHome()),
      ),
    );
    await tester.tap(find.byKey(const Key('test_open_editor')));
    await _pumpUntil(
      tester,
      () =>
          find
              .byKey(const Key('account_edit_username'))
              .evaluate()
              .isNotEmpty &&
          auth.detailReads > 0,
    );
    // Settle the initial detail-read render, before triggering any mutation.
    await tester.pump();
  }
}

// Bound waits advance fake widget time briefly and don't consume the five-
// second success SnackBar like pumpAndSettle() sometimes can.
Future<void> _pumpUntil(WidgetTester tester, bool Function() condition) async {
  for (var i = 0; i < 50 && !condition(); i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue, reason: 'Expected widget state did not appear.');
}

Future<void> _sendCode(
  WidgetTester tester, {
  String email = 'replacement@example.test',
  String password = 'fictional-password',
}) async {
  // In the initial form: username, phone, new email, password.
  await tester.enterText(find.byType(TextField).at(2), email);
  await tester.enterText(
    find.byKey(const Key('account_current_password')),
    password,
  );
  await tester.tap(find.byKey(const Key('account_request_email_code')));
  await tester.pump();
}

void main() {
  testWidgets('Driver saves username and phone once, then returns to Profile', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);

    await tester.enterText(
      find.byKey(const Key('account_edit_username')),
      'driver_renamed',
    );
    await tester.enterText(find.byType(TextField).at(1), '0771234567');
    await tester.tap(find.byKey(const Key('account_save_details')));

    await _pumpUntil(
      tester,
      () => find
          .text('Account details updated successfully.')
          .evaluate()
          .isNotEmpty,
    );
    expect(h.auth.edits, 1);
    expect(h.auth.submittedUsername, 'driver_renamed');
    expect(h.auth.submittedPhone, '0771234567');
    expect(h.session.reloads, 2);
    expect(find.byKey(const Key('test_open_editor')), findsOneWidget);
    // The parent SnackBar can appear while the popped route is still
    // completing its reverse transition. Wait for route disposal too.
    await _pumpUntil(
      tester,
      () => find.byType(AccountEditingScreen).evaluate().isEmpty,
    );
    expect(find.byType(AccountEditingScreen), findsNothing);
  });

  testWidgets('Provider can update username without changing account role', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester, role: 'provider');
    await tester.enterText(
      find.byKey(const Key('account_edit_username')),
      'provider_renamed',
    );
    await tester.tap(find.byKey(const Key('account_save_details')));

    await _pumpUntil(
      tester,
      () => find.byType(AccountEditingScreen).evaluate().isEmpty,
    );
    expect(h.auth.edits, 1);
    expect(h.auth.submittedUsername, 'provider_renamed');
    expect(h.session.currentUser?.role, 'provider');
    expect(h.session.currentUser?.id, 202);
  });

  testWidgets('A duplicate email stays on the request form with inline error', (
    tester,
  ) async {
    final h = _Harness();
    h.auth.requestFailure = const ApiException(
      'Please check the information and try again.',
      statusCode: 400,
      fieldErrors: {
        'new_email': ['This email address is already registered.'],
      },
    );
    await h.mount(tester);
    await _sendCode(tester, email: 'already.used@example.test');

    await _pumpUntil(
      tester,
      () => find
          .text('This email address is already registered.')
          .evaluate()
          .isNotEmpty,
    );
    expect(h.auth.codeRequests, 1);
    expect(h.auth.requestedEmail, 'already.used@example.test');
    expect(h.auth.confirmations, 0);
    expect(find.byKey(const Key('account_confirm_email_code')), findsNothing);
    expect(find.text('Current email'), findsOneWidget);
    expect(find.text(_driver.email), findsOneWidget);
    final currentEmail = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .singleWhere((widget) => widget.data == _driver.email);
    expect(currentEmail.style?.fontWeight, FontWeight.w700);
    expect(h.session.isAuthenticated, isTrue);
  });

  testWidgets('An unchanged email is rejected without making a request', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await tester.enterText(find.byType(TextField).at(2), _driver.email);
    await tester.enterText(
      find.byKey(const Key('account_current_password')),
      'fictional-password',
    );
    await tester.tap(find.byKey(const Key('account_request_email_code')));
    await tester.pump();

    expect(find.text('Enter a different email address.'), findsOneWidget);
    expect(h.auth.codeRequests, 0);
  });

  testWidgets(
    'Email confirmation shows SnackBar and requires explicit sign-out',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      await _sendCode(tester);
      await _pumpUntil(
        tester,
        () => find
            .byKey(const Key('account_confirm_email_code'))
            .evaluate()
            .isNotEmpty,
      );
      // Once the request succeeds, the existing email is still the signed-in one.
      expect(h.session.currentUser?.email, _driver.email);
      expect(h.auth.requestedEmail, 'replacement@example.test');

      await tester.enterText(find.byType(TextField).last, '12345678');
      await tester.tap(find.byKey(const Key('account_confirm_email_code')));
      await _pumpUntil(
        tester,
        () => find.text(_changeSuccess).evaluate().isNotEmpty,
      );
      expect(find.byKey(const Key('account_email_signout')), findsOneWidget);
      expect(h.auth.confirmations, 1);
      expect(h.auth.confirmedCode, '12345678');
      expect(h.session.logoutCalls, 0);
      expect(h.session.isAuthenticated, isTrue);

      await tester.tap(find.byKey(const Key('account_email_signout')));
      await _pumpUntil(
        tester,
        () => find.text('TEST_LOGIN_SCREEN').evaluate().isNotEmpty,
      );
      expect(h.session.logoutCalls, 1);
      expect(h.session.isAuthenticated, isFalse);
      // The fake login surface may be visible before the obsolete editor
      // route has finished its reverse transition.
      await _pumpUntil(
        tester,
        () => find.byType(AccountEditingScreen).evaluate().isEmpty,
      );
      expect(find.byType(AccountEditingScreen), findsNothing);
    },
  );

  testWidgets('Invalid confirmation never exposes the success or sign-out UI', (
    tester,
  ) async {
    final h = _Harness();
    h.auth.confirmFailure = const ApiException(
      'The verification code is incorrect or expired.',
      statusCode: 400,
    );
    await h.mount(tester);
    await _sendCode(tester);
    await _pumpUntil(
      tester,
      () => find
          .byKey(const Key('account_confirm_email_code'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.enterText(find.byType(TextField).last, '99999999');
    await tester.tap(find.byKey(const Key('account_confirm_email_code')));
    await _pumpUntil(
      tester,
      () => find
          .text('The verification code is incorrect or expired.')
          .evaluate()
          .isNotEmpty,
    );

    expect(h.auth.confirmations, 1);
    expect(find.byKey(const Key('account_email_signout')), findsNothing);
    expect(h.session.logoutCalls, 0);
    expect(h.session.isAuthenticated, isTrue);
  });

  testWidgets('In-flight code request cannot be submitted twice', (
    tester,
  ) async {
    final h = _Harness();
    final pending = Completer<String>();
    h.auth.pendingRequest = pending;
    await h.mount(tester);
    await _sendCode(tester);
    await _pumpUntil(tester, () => h.auth.codeRequests == 1);

    final requestButton = tester.widget<FilledButton>(
      find.byKey(const Key('account_request_email_code')),
    );
    expect(requestButton.onPressed, isNull);
    expect(h.auth.codeRequests, 1);

    pending.complete('Verification code sent.');
    await _pumpUntil(
      tester,
      () => find
          .byKey(const Key('account_confirm_email_code'))
          .evaluate()
          .isNotEmpty,
    );
    expect(h.auth.codeRequests, 1);
  });

  testWidgets('Old account cannot display a late profile read after logout', (
    tester,
  ) async {
    final h = _Harness();
    final pending = Completer<EditableAccountDetails>();
    h.auth.pendingDetails = pending;
    await h.mount(tester);
    h.session.showLogin();
    await tester.pump();

    pending.complete(
      const EditableAccountDetails(
        username: 'private_old_username',
        phoneNumber: '0779876543',
      ),
    );
    await tester.pump();
    expect(find.text('private_old_username'), findsNothing);
    expect(find.text('0779876543'), findsNothing);
    expect(find.text('Your account session has changed.'), findsOneWidget);
  });
}
