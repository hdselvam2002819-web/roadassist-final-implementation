import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/config/app_theme.dart';
import 'package:roadassist_mobile/main.dart';
import 'package:roadassist_mobile/screens/admin/admin_info_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/screens/driver/driver_home_screen.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/screens/shared/startup_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/profile_image_picker.dart';
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Invalid fictional labels, never real JWTs or credentials.
const _accessA = 'role-fixture-access-a';
const _renewedAccessA = 'role-fixture-renewed-access-a';
const _expiredAccessA = 'role-fixture-expired-access-a';
const _refreshA = 'role-fixture-refresh-a';
const _accessB = 'role-fixture-access-b';
const _refreshB = 'role-fixture-refresh-b';

const _adminMessage =
    'Administrator accounts are managed through the RoadAssist admin interface.';

const _unsupportedMessage =
    'This account type is not supported in the mobile app. '
    'Please use Logout to sign out, then contact the administrator.';

const _longUsername =
    'fictional_username_with_a_very_long_continuous_identifier_'
    'for_accessibility_and_wrapping_validation_only';

const _roles = ['driver', 'provider', 'admin'];

const _unsupportedRoles = [
  'unknown_role_fixture',
  '',
  'Driver',
  'Provider',
  'ADMIN',
  ' driver ',
];

const _contentPrefixes = [
  'driver_home',
  'provider_home',
  'admin_info',
  'unsupported_account',
];

Finder get _logout => find.byKey(const Key('authenticated_logout_button'));

Map<String, dynamic> _profile(int id, String role, {String? username}) {
  return {
    'id': id,
    'username': username ?? 'fictional_user_$id',
    'email': 'role_user_$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': null,
  };
}

Response<dynamic> _response(String path, Object? data) {
  return Response<dynamic>(
    requestOptions: RequestOptions(path: path),
    statusCode: 200,
    data: data,
  );
}

class _Gate {
  bool entered = false;
  final _released = Completer<void>();

  Future<void> pause() {
    entered = true;
    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) {
      _released.complete();
    }
  }
}

class _MemoryStorage extends TokenStorageService {
  String? access;
  String? refresh;
  bool marker = false;

  bool leaveRefresh = false;
  int clearCalls = 0;
  _Gate? clearGate;

  @override
  Future<String?> readAccessToken() async => access;

  @override
  Future<String?> readRefreshToken() async => refresh;

  @override
  Future<bool> readRestorationSuppressed() async => marker;

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    access = token;
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refresh = token;
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;

    final gate = clearGate;
    clearGate = null;

    if (gate != null) {
      await gate.pause();
    }

    access = null;

    if (!leaveRefresh) {
      refresh = null;
    }
  }
}

// Fail closed if an inherited API method accidentally reaches Dio.
class _NoNetworkAdapter implements HttpClientAdapter {
  int dispatches = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    dispatches++;
    throw StateError('Unexpected transport dispatch in role navigation test.');
  }

  @override
  void close({bool force = false}) {}
}

class _FakeApiClient extends ApiClient {
  _FakeApiClient(super.storage, Dio dio, {required this.accountA})
    : super(dio: dio);

  Map<String, dynamic> accountA;
  final accountB = _profile(2, 'provider');

  Map<String, dynamic>? loginProfileOverride;
  _Gate? identityGate;

  int loginCalls = 0;
  int meCalls = 0;
  int refreshCalls = 0;
  int logoutCalls = 0;

  final unexpectedCalls = <String>[];

  Never _unexpected(String operation) {
    unexpectedCalls.add(operation);
    throw StateError('Unexpected fake API operation.');
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    if (path == ApiConfig.loginEndpoint) {
      loginCalls++;

      if (data is! Map) {
        return _unexpected('login-body');
      }

      final email = data['email'];
      final isB = email == accountB['email'];

      if (!isB && email != accountA['email']) {
        return _unexpected('login-account');
      }

      final profile = isB ? accountB : loginProfileOverride ?? accountA;

      return _response(path, {
        'access': isB ? _accessB : _accessA,
        'refresh': isB ? _refreshB : _refreshA,
        'user': Map<String, dynamic>.from(profile),
      });
    }

    if (path == ApiConfig.tokenRefreshEndpoint) {
      refreshCalls++;

      if (data is! Map || data['refresh'] != _refreshA) {
        return _unexpected('refresh-body');
      }

      // Current backend contract: access renewal without refresh rotation.
      return _response(path, {'access': _renewedAccessA});
    }

    return _unexpected('post-path');
  }

  @override
  Future<Response<dynamic>> getWithAccessToken(
    String path, {
    required String accessToken,
  }) async {
    if (path != ApiConfig.meEndpoint) {
      return _unexpected('identity-path');
    }

    meCalls++;

    if (accessToken == _expiredAccessA) {
      throw const ApiException('Fictional access rejected.', statusCode: 401);
    }

    final Map<String, dynamic> profile;

    if (accessToken == _accessA || accessToken == _renewedAccessA) {
      profile = Map<String, dynamic>.from(accountA);
    } else if (accessToken == _accessB) {
      profile = Map<String, dynamic>.from(accountB);
    } else {
      return _unexpected('identity-credential');
    }

    final gate = identityGate;
    identityGate = null;

    if (gate != null) {
      await gate.pause();
    }

    return _response(path, profile);
  }

  @override
  Future<Response<dynamic>> logoutWithCapturedCredentials(
    LogoutCredentialSnapshot credentials,
  ) async {
    logoutCalls++;

    final isA =
        credentials.userId == 1 &&
        (credentials.accessToken == _accessA ||
            credentials.accessToken == _renewedAccessA) &&
        credentials.refreshToken == _refreshA;

    final isB =
        credentials.userId == 2 &&
        credentials.accessToken == _accessB &&
        credentials.refreshToken == _refreshB;

    if (!isA && !isB) {
      return _unexpected('logout-capture');
    }

    return _response(ApiConfig.logoutEndpoint, {
      'message': 'Fictional logout confirmed.',
    });
  }
}

// Observe UI-started logout without replacing production behaviour.
class _ObservedController extends SessionController {
  _ObservedController(super.authService, this.observe);

  final void Function(Future<void>) observe;

  // This fixture verifies role navigation and secure Logout, not the
  // Profile screen's automatic account refresh. Opening Profile only to
  // reach Logout must not start an unrelated Dio GET under FakeAsync.
  // Dedicated profile tests continue covering the real refresh behavior.
  @override
  bool get canReloadProfile => false;

  @override
  Future<void> logout() {
    final operation = super.logout();
    observe(operation);
    return operation;
  }
}

class _Fixture {
  _Fixture({String role = 'driver', String username = 'fictional_user_1'}) {
    dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl));
    dio.httpClientAdapter = adapter;

    api = _FakeApiClient(
      storage,
      dio,
      accountA: _profile(1, role, username: username),
    );

    auth = AuthService(api, storage);
    session = _ObservedController(auth, (operation) {
      watch(operation);
    });

    api.setRuntimeRenewalCallback(session.renewAuthenticatedSession);

    expect(identical(auth.sessionTokens, api.sessionTokens), isTrue);
    expect(identical(api.sessionTokens.storage, storage), isTrue);
  }

  final storage = _MemoryStorage();
  final adapter = _NoNetworkAdapter();
  final gates = <_Gate>[];
  final errors = <Object>[];
  final _pending = <Future<void>>[];

  late final Dio dio;
  late final _FakeApiClient api;
  late final AuthService auth;
  late final _ObservedController session;

  SessionTokenCoordinator get tokens => api.sessionTokens;

  _Gate gate() {
    final value = _Gate();
    gates.add(value);
    return value;
  }

  Future<T> watch<T>(Future<T> operation) {
    _pending.add(
      operation.then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          errors.add(error);
        },
      ),
    );

    return operation;
  }

  Future<bool> login({bool accountB = false}) {
    final profile = accountB ? api.accountB : api.accountA;

    return watch(
      session.login(
        email: profile['email'] as String,
        password: 'fictional-role-login-input',
      ),
    );
  }

  Future<void> drain() async {
    var consumed = 0;

    while (consumed < _pending.length) {
      final batch = _pending.skip(consumed).toList();
      consumed = _pending.length;
      await Future.wait<void>(batch);
    }
  }

  void releaseAll() {
    for (final gate in gates) {
      gate.release();
    }
  }

  Widget app({double textScale = 1}) {
    return MultiProvider(
      providers: [
        // Match the production app's Profile dependencies. These fixtures
        // remain offline and use a non-Android gallery picker.
        createStartupGalleryPickerProvider(
          createPicker: () => ProfileImagePicker(isAndroid: false),
        ),
        Provider<ProfileService>(create: (_) => ProfileService(api)),
        Provider<AuthService>.value(value: auth),
        ChangeNotifierProvider<SessionController>.value(value: session),
      ],
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        builder: (context, child) {
          return MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          );
        },
        home: const SessionGate(),
      ),
    );
  }

  void dispose() {
    session.dispose();
    tokens.dispose();
    dio.close(force: true);
  }
}

Future<void> _withFixture(
  WidgetTester tester,
  Future<void> Function(_Fixture fixture) body, {
  String role = 'driver',
  String username = 'fictional_user_1',
  Size? surfaceSize,
  double textScale = 1,
}) async {
  final fixture = _Fixture(role: role, username: username);

  try {
    if (surfaceSize != null) {
      await tester.binding.setSurfaceSize(surfaceSize);
    }

    await tester.pumpWidget(fixture.app(textScale: textScale));
    await body(fixture);

    expect(tester.takeException(), isNull);
    expect(fixture.errors, isEmpty);
    expect(fixture.api.unexpectedCalls, isEmpty);
    expect(fixture.adapter.dispatches, 0);
  } finally {
    fixture.releaseAll();

    try {
      await fixture.drain();
    } finally {
      try {
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        fixture.dispose();

        if (surfaceSize != null) {
          await tester.binding.setSurfaceSize(null);
        }
      }
    }
  }
}

String _prefix(String role) {
  return switch (role) {
    'driver' => 'driver_home',
    'provider' => 'provider_home',
    'admin' => 'admin_info',
    _ => 'unsupported_account',
  };
}

String _text(WidgetTester tester, String key) {
  return tester.widget<Text>(find.byKey(Key(key))).data!;
}

String _visibleText(WidgetTester tester) {
  return tester
      .widgetList<Text>(find.byType(Text))
      .map((widget) => widget.data ?? widget.textSpan?.toPlainText() ?? '')
      .join('\n');
}

void _expectNoProtectedContent() {
  expect(find.byType(DriverHomeScreen), findsNothing);
  expect(find.byType(ProviderHomeScreen), findsNothing);
  expect(find.byType(AdminInfoScreen), findsNothing);

  for (final prefix in _contentPrefixes) {
    expect(find.byKey(Key('${prefix}_content')), findsNothing);
  }

  expect(_logout, findsNothing);
}

void _expectDestination(
  WidgetTester tester,
  String role,
  String username, {
  int id = 1,
}) {
  final expectedType = switch (role) {
    'driver' => DriverHomeScreen,
    'provider' => ProviderHomeScreen,
    'admin' => AdminInfoScreen,
    _ => null,
  };

  for (final type in [DriverHomeScreen, ProviderHomeScreen, AdminInfoScreen]) {
    expect(
      find.byType(type),
      type == expectedType ? findsOneWidget : findsNothing,
    );
  }

  final prefix = _prefix(role);

  for (final candidate in _contentPrefixes) {
    expect(
      find.byKey(Key('${candidate}_content')),
      candidate == prefix ? findsOneWidget : findsNothing,
    );
  }

  expect(
    find.byKey(ValueKey<String>('authenticated:$id:$role')),
    findsOneWidget,
  );

  expect(find.byType(LoginScreen), findsNothing);
  expect(find.byType(StartupScreen), findsNothing);
  // Driver and Provider now expose logout only in their Profile tab.
  if (role == 'driver' || role == 'provider') {
    expect(_logout, findsNothing);
  } else {
    expect(_logout, findsOneWidget);
    expect(tester.widget<TextButton>(_logout).onPressed, isNotNull);
  }

  if (expectedType == null) {
    expect(
      _text(tester, 'unsupported_account_heading'),
      'Account type not supported',
    );
    expect(_text(tester, 'unsupported_account_message'), _unsupportedMessage);
  } else {
    expect(_text(tester, '${prefix}_welcome'), 'Welcome, $username');

    final heading = switch (role) {
      'driver' => 'Driver Home',
      'provider' => 'Provider Home',
      _ => 'Administrator',
    };

    final accountType = switch (role) {
      'driver' => 'Driver Account',
      'provider' => 'Provider Account',
      _ => 'Administrator Account',
    };

    expect(_text(tester, '${prefix}_heading'), heading);
    expect(_text(tester, '${prefix}_account_type'), accountType);
  }

  if (role == 'admin') {
    expect(_text(tester, 'admin_info_message'), _adminMessage);
  }
}

// A Logout tap now opens a confirmation dialog. Start secure logout only
// after explicitly confirming; no cleanup is performed by the first tap.
Future<void> _confirmLogout(WidgetTester tester) async {
  if (_logout.evaluate().isEmpty) {
    await tester.tap(find.byKey(const Key('account_profile_button')));
    await tester.pump();
  }
  expect(_logout, findsOneWidget);
  await tester.ensureVisible(_logout);
  await tester.tap(_logout);
  await tester.pump();

  expect(find.byKey(const Key('logout_confirmation_dialog')), findsOneWidget);

  await tester.tap(find.byKey(const Key('logout_confirm_button')));
  await tester.pump();
}

Future<void> _tapLogout(WidgetTester tester, _Fixture fixture) async {
  await _confirmLogout(tester);
  await fixture.drain();
  await tester.pump();
}

void main() {
  testWidgets('signed-out state has Login and no authenticated destination', (
    tester,
  ) async {
    await _withFixture(tester, (f) async {
      await f.watch(f.session.restoreSession());
      await tester.pump();

      expect(find.byType(LoginScreen), findsOneWidget);
      _expectNoProtectedContent();
      expect(f.session.isAuthenticated, isFalse);
      expect(f.api.loginCalls, 0);
      expect(f.api.meCalls, 0);
      expect(f.api.refreshCalls, 0);
    });
  });

  for (final role in _roles) {
    testWidgets('$role Login selects only its validated destination', (
      tester,
    ) async {
      await _withFixture(tester, (f) async {
        expect(await f.login(), isTrue);
        await tester.pump();

        _expectDestination(tester, role, 'fictional_user_1');
        expect(
          find.byKey(const Key('role_header_chip_driver')),
          role == 'driver' ? findsOneWidget : findsNothing,
        );
        expect(
          find.byKey(const Key('role_header_chip_garage')),
          role == 'provider' ? findsOneWidget : findsNothing,
        );
        expect(f.session.currentUser?.role, role);
        expect(f.tokens.activeTokens?.validatedUserId, 1);
        expect(f.api.loginCalls, 1);
        expect(f.api.meCalls, 1);
        expect(f.api.refreshCalls, 0);

        if (role == 'admin') {
          // The only button is the shared Logout action.
          expect(find.byType(TextButton), findsOneWidget);
          expect(find.byType(FilledButton), findsNothing);
          expect(find.byType(OutlinedButton), findsNothing);
          expect(find.byType(IconButton), findsNothing);
          expect(find.byType(TextField), findsNothing);
          expect(find.byType(TextFormField), findsNothing);
        }
      }, role: role);
    });
  }

  for (final role in ['driver', 'provider']) {
    testWidgets('$role shows Logout only in the Profile app bar', (
      tester,
    ) async {
      await _withFixture(tester, (f) async {
        expect(await f.login(), isTrue);
        await tester.pump();
        expect(_logout, findsNothing);
        final roleChip = Key(
          role == 'driver'
              ? 'role_header_chip_driver'
              : 'role_header_chip_garage',
        );
        expect(find.byKey(roleChip), findsOneWidget);

        await tester.tap(find.byKey(const Key('account_profile_button')));
        await tester.pump();
        expect(_logout, findsOneWidget);
        // The authenticated chip is hidden on Profile, not just relabeled.
        expect(find.byKey(roleChip), findsNothing);
        await tester.tap(find.byKey(const Key('account_home_button')));
        await tester.pump();
        expect(find.byKey(roleChip), findsOneWidget);
        expect(_logout, findsNothing);
        await tester.tap(find.byKey(const Key('account_profile_button')));
        await tester.pump();
        expect(_logout, findsOneWidget);
        expect(
          find.ancestor(of: _logout, matching: find.byType(AppBar)),
          findsOneWidget,
        );
      }, role: role);
    });
  }

  for (final role in _unsupportedRoles) {
    testWidgets('unsupported role "$role" receives only the safe fallback', (
      tester,
    ) async {
      await _withFixture(tester, (f) async {
        expect(await f.login(), isTrue);
        await tester.pump();

        _expectDestination(tester, role, 'fictional_user_1');
        expect(f.api.meCalls, 1);

        // An empty string cannot meaningfully be checked as a substring.
        if (role.isNotEmpty) {
          expect(_visibleText(tester), isNot(contains(role)));
        }

        expect(find.text('Welcome, fictional_user_1'), findsNothing);
      }, role: role);
    });
  }

  testWidgets('pending identity validation exposes no role destination', (
    tester,
  ) async {
    await _withFixture(tester, (f) async {
      final identity = f.gate();
      f.api.identityGate = identity;

      final login = f.login();

      // Flush in-memory work until it reaches the explicit barrier.
      await tester.pump();

      expect(identity.entered, isTrue);
      expect(f.session.isAuthenticated, isFalse);
      expect(f.session.currentUser, isNull);
      _expectNoProtectedContent();
      expect(f.api.loginCalls, 1);
      expect(f.api.meCalls, 1);

      identity.release();
      expect(await login, isTrue);
      await tester.pump();

      _expectDestination(tester, 'driver', 'fictional_user_1');
      expect(f.api.meCalls, 1);
    });
  });

  testWidgets(
    'validated me profile overrides unvalidated Login role and name',
    (tester) async {
      await _withFixture(tester, (f) async {
        f.api.loginProfileOverride = {
          ...f.api.accountA,
          'role': 'provider',
          'username': 'unvalidated_profile_name',
        };

        expect(await f.login(), isTrue);
        await tester.pump();

        _expectDestination(tester, 'driver', 'fictional_user_1');
        expect(find.text('Welcome, unvalidated_profile_name'), findsNothing);
        expect(f.session.currentUser?.role, 'driver');
        expect(f.api.meCalls, 1);
      });
    },
  );

  for (final role in _roles) {
    for (final expired in [false, true]) {
      final mode = expired ? 'refresh-based' : 'saved-access';

      testWidgets('$role $mode restoration selects the validated destination', (
        tester,
      ) async {
        await _withFixture(tester, (f) async {
          f.storage
            ..access = expired ? _expiredAccessA : _accessA
            ..refresh = _refreshA;

          await f.watch(f.session.restoreSession());
          await tester.pump();

          _expectDestination(tester, role, 'fictional_user_1');
          expect(f.session.isAuthenticated, isTrue);
          expect(f.tokens.activeTokens?.validatedUserId, 1);
          expect(f.api.loginCalls, 0);
          expect(f.api.meCalls, expired ? 2 : 1);
          expect(f.api.refreshCalls, expired ? 1 : 0);
          expect(f.storage.clearCalls, 0);
          expect(f.storage.marker, isFalse);
        }, role: role);
      });
    }
  }

  testWidgets(
    'Logout removes Account A before Account B validation and content',
    (tester) async {
      await _withFixture(tester, (f) async {
        expect(await f.login(), isTrue);
        await tester.pump();

        _expectDestination(tester, 'driver', 'fictional_user_1');
        final oldElement = tester.element(find.byType(DriverHomeScreen));
        final deletion = f.gate();
        f.storage.clearGate = deletion;

        await _confirmLogout(tester);

        expect(deletion.entered, isTrue);
        expect(f.session.isAuthenticated, isFalse);
        expect(find.byType(StartupScreen), findsOneWidget);
        expect(find.text('Signing out…'), findsOneWidget);
        expect(find.byType(LoginScreen), findsNothing);
        _expectNoProtectedContent();
        expect(oldElement.mounted, isFalse);

        deletion.release();
        await f.drain();
        await tester.pump();

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(f.session.logoutResult!.localCleanupVerified, isTrue);
        expect(f.storage.access, isNull);
        expect(f.storage.refresh, isNull);
        _expectNoProtectedContent();

        final loginContext = tester.element(find.byType(LoginScreen));
        expect(ModalRoute.of(loginContext)!.isFirst, isTrue);
        expect(Navigator.of(loginContext).canPop(), isFalse);

        await tester.binding.handlePopRoute();
        await tester.pump();

        expect(find.byType(LoginScreen), findsOneWidget);
        _expectNoProtectedContent();

        final identity = f.gate();
        f.api.identityGate = identity;
        final loginB = f.login(accountB: true);

        await tester.pump();

        expect(identity.entered, isTrue);
        _expectNoProtectedContent();
        expect(find.text('Welcome, fictional_user_1'), findsNothing);
        expect(find.text('Welcome, fictional_user_2'), findsNothing);

        identity.release();
        expect(await loginB, isTrue);
        await tester.pump();

        _expectDestination(tester, 'provider', 'fictional_user_2', id: 2);
        expect(find.text('Welcome, fictional_user_1'), findsNothing);
        expect(f.api.loginCalls, 2);
        expect(f.api.meCalls, 2);
        expect(f.api.refreshCalls, 0);
        expect(f.api.logoutCalls, 1);
      });
    },
  );

  testWidgets(
    'validated same-account role update replaces the keyed destination',
    (tester) async {
      await _withFixture(tester, (f) async {
        expect(await f.login(), isTrue);
        await tester.pump();

        _expectDestination(tester, 'driver', 'fictional_user_1');

        final oldElement = tester.element(find.byType(DriverHomeScreen));
        final version = f.tokens.version;
        final revision = f.tokens.activeCredentialSnapshot!.revision;

        f.api.accountA = {
          ...f.api.accountA,
          'role': 'provider',
          'username': 'updated_provider_fixture',
        };

        await f.watch(f.session.renewAuthenticatedSession(version: version));
        await tester.pump();

        _expectDestination(tester, 'provider', 'updated_provider_fixture');
        expect(oldElement.mounted, isFalse);
        expect(
          find.byKey(const ValueKey<String>('authenticated:1:driver')),
          findsNothing,
        );
        expect(find.text('Welcome, fictional_user_1'), findsNothing);
        expect(f.session.currentUser?.id, 1);
        expect(f.tokens.version, version);
        expect(f.tokens.activeCredentialSnapshot!.revision, revision + 1);
        expect(f.api.loginCalls, 1);
        expect(f.api.meCalls, 2);
        expect(f.api.refreshCalls, 1);
        expect(f.storage.clearCalls, 0);
      });
    },
  );

  testWidgets('presentation rebuilds do not request me or change lifecycle', (
    tester,
  ) async {
    await _withFixture(tester, (f) async {
      expect(await f.login(), isTrue);
      await tester.pump();

      final version = f.tokens.version;
      final revision = f.tokens.activeCredentialSnapshot!.revision;

      for (var index = 0; index < 3; index++) {
        await tester.pumpWidget(f.app());
        await tester.pump();

        _expectDestination(tester, 'driver', 'fictional_user_1');
        expect(f.api.loginCalls, 1);
        expect(f.api.meCalls, 1);
        expect(f.api.refreshCalls, 0);
        expect(f.tokens.version, version);
        expect(f.tokens.activeCredentialSnapshot!.revision, revision);
      }
    });
  });

  for (final role in ['driver', 'provider', 'admin', 'unknown_role_fixture']) {
    testWidgets('$role supports narrow enlarged text and parent scrolling', (
      tester,
    ) async {
      await _withFixture(
        tester,
        (f) async {
          expect(await f.login(), isTrue);
          await tester.pump();

          _expectDestination(tester, role, _longUsername);
          expect(tester.takeException(), isNull);

          final prefix = _prefix(role);
          final content = find.byKey(Key('${prefix}_content'));

          expect(tester.getSize(content).width, lessThanOrEqualTo(272));

          final semantics = tester.ensureSemantics();

          try {
            await tester.pump();

            if (role == 'driver' || role == 'provider') {
              expect(_logout, findsNothing);
            } else {
              expect(
                tester.semantics.find(_logout),
                isSemantics(
                  label: 'Logout',
                  isButton: true,
                  isEnabled: true,
                  hasTapAction: true,
                ),
              );
              final size = tester.getSize(_logout);
              expect(size.width, greaterThanOrEqualTo(48));
              expect(size.height, greaterThanOrEqualTo(48));
            }
          } finally {
            semantics.dispose();
          }

          expect(find.byType(SingleChildScrollView), findsOneWidget);

          final scrollable = tester.state<ScrollableState>(
            find.byType(Scrollable),
          );

          expect(scrollable.position.maxScrollExtent, greaterThan(0));

          final lastKey = switch (role) {
            'driver' => 'driver_home_upcoming_message',
            'provider' => 'provider_home_upcoming_message',
            'admin' => 'admin_info_message',
            _ => 'unsupported_account_message',
          };

          final lastContent = find.byKey(Key(lastKey));
          await tester.ensureVisible(lastContent);
          await tester.pump();

          expect(scrollable.position.pixels, greaterThan(0));
          expect(
            tester
                .getRect(lastContent)
                .overlaps(tester.getRect(find.byType(SingleChildScrollView))),
            isTrue,
          );
          expect(tester.takeException(), isNull);
          expect(f.api.meCalls, 1);
        },
        role: role,
        username: _longUsername,
        surfaceSize: const Size(320, 480),
        textScale: 2,
      );
    });
  }

  testWidgets('failed Logout cleanup exposes recovery, never a role or Login', (
    tester,
  ) async {
    await _withFixture(tester, (f) async {
      expect(await f.login(), isTrue);
      await tester.pump();

      f.storage.leaveRefresh = true;
      await _tapLogout(tester, f);

      expect(f.session.status, SessionStatus.suppressed);
      expect(f.session.logoutResult!.localCleanupVerified, isFalse);
      expect(find.byType(StartupScreen), findsOneWidget);
      expect(find.text('Retry Device Cleanup'), findsOneWidget);
      expect(find.text('Use Login Instead'), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);
      _expectNoProtectedContent();

      expect(f.storage.access, isNull);
      expect(f.storage.refresh, _refreshA);
      expect(f.storage.marker, isTrue);
      expect(f.storage.clearCalls, 1);

      final version = f.tokens.version;
      final message = f.session.errorMessage;

      expect(await f.login(accountB: true), isFalse);
      f.session.showLogin();
      await tester.pump();

      expect(f.tokens.version, version);
      expect(f.session.errorMessage, message);
      expect(f.api.loginCalls, 1);
      expect(f.api.meCalls, 1);
      expect(find.byType(LoginScreen), findsNothing);
      _expectNoProtectedContent();

      final route = ModalRoute.of(tester.element(find.byType(StartupScreen)))!;

      expect(route.popDisposition, RoutePopDisposition.doNotPop);
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pump();

      expect(find.text('Retry Device Cleanup'), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
      _expectNoProtectedContent();
    });
  });

  testWidgets('unsupported account retains working secure Logout', (
    tester,
  ) async {
    await _withFixture(tester, (f) async {
      expect(await f.login(), isTrue);
      await tester.pump();

      _expectDestination(tester, 'unknown_role_fixture', 'fictional_user_1');

      await _tapLogout(tester, f);

      expect(find.byType(LoginScreen), findsOneWidget);
      _expectNoProtectedContent();
      expect(f.session.logoutResult!.localCleanupVerified, isTrue);
      expect(f.session.logoutResult!.remoteRevocationConfirmed, isTrue);
      expect(f.storage.access, isNull);
      expect(f.storage.refresh, isNull);
      expect(f.storage.marker, isTrue);
      expect(f.api.logoutCalls, 1);
      expect(f.api.refreshCalls, 0);
    }, role: 'unknown_role_fixture');
  });
}
