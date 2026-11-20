import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/config/app_theme.dart';
import 'package:roadassist_mobile/main.dart';
import 'package:roadassist_mobile/screens/admin/admin_info_screen.dart';
import 'package:roadassist_mobile/screens/auth/forgot_password_screen.dart';
import 'package:roadassist_mobile/screens/auth/login_screen.dart';
import 'package:roadassist_mobile/screens/auth/reset_password_screen.dart';
import 'package:roadassist_mobile/screens/driver/driver_home_screen.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/screens/shared/startup_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/profile_image_picker.dart';
import 'package:roadassist_mobile/services/profile_service.dart';
import 'package:roadassist_mobile/services/session_token_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

// Deliberately fictional labels, not JWTs or real credentials.
const _accessA = 'fixture-widget-account-a-access';
const _refreshA = 'fixture-widget-account-a-refresh';
const _accessB = 'fixture-widget-account-b-access';
const _refreshB = 'fixture-widget-account-b-refresh';
const _password = 'fixture-widget-login-password';
const _privateText = 'fixture-private-backend-diagnostic';

const _confirmedNotice = 'You\'ve logged out successfully.';

const _unconfirmedNotice =
    'You\'ve signed out on this device, but we couldn\'t confirm '
    'sign-out with the server.';

const _watchdog = Duration(seconds: 5);

const _sensitiveValues = [
  _accessA,
  _refreshA,
  _accessB,
  _refreshB,
  _password,
  _privateText,
];

Finder get _logout => find.byKey(const Key('authenticated_logout_button'));

Finder get _retry => find.byKey(const Key('session_startup_retry'));

Finder get _notice => find.byKey(const Key('login_logout_notice'));

Map<String, dynamic> _user(int id, String role) {
  return {
    'id': id,
    'username': 'fictional_user_$id',
    'email': 'user$id@example.test',
    'role': role,
    'phone_number': '0000000000',
    'is_email_verified': true,
    'profile_image': null,
  };
}

ResponseBody _json(int status, Object? body) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
}

class _Gate {
  _Gate(this.label);

  final String label;
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get reached => _entered.future;

  Future<void> pause() {
    if (!_entered.isCompleted) {
      _entered.complete();
    }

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
  bool failSuppressionWrites = false;
  bool failRefreshDeletion = false;
  bool failVerificationReads = false;
  bool throwAfterDeletion = false;

  int clearCalls = 0;
  _Gate? pauseClear;

  final events = <String>[];

  @override
  Future<String?> readAccessToken() async {
    events.add('read:access');

    if (clearCalls > 0 && failVerificationReads) {
      throw StateError(_privateText);
    }

    return access;
  }

  @override
  Future<String?> readRefreshToken() async {
    events.add('read:refresh');

    if (clearCalls > 0 && failVerificationReads) {
      throw StateError(_privateText);
    }

    return refresh;
  }

  @override
  Future<bool> readRestorationSuppressed() async {
    events.add('read:marker');
    return marker;
  }

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    events.add('marker:$suppressed');

    if (suppressed && failSuppressionWrites) {
      throw StateError(_privateText);
    }

    marker = suppressed;
  }

  @override
  Future<void> saveAccessToken(String token) async {
    access = token;
    events.add('save:access');
  }

  @override
  Future<void> saveRefreshToken(String token) async {
    refresh = token;
    events.add('save:refresh');
  }

  @override
  Future<void> clearTokens() async {
    clearCalls++;
    events.add('clear:start');

    final pause = pauseClear;
    pauseClear = null;

    if (pause != null) {
      await pause.pause();
    }

    events.add('delete:access');
    access = null;

    events.add('delete:refresh');

    if (!leaveRefresh && !failRefreshDeletion) {
      refresh = null;
    }

    events.add('clear:done');

    if (failRefreshDeletion || throwAfterDeletion) {
      throw StateError(_privateText);
    }
  }
}

// Observation only. Return the exact production Future to preserve
// the controller's asynchronous ordering.
class _ObservedCoordinator extends SessionTokenCoordinator {
  _ObservedCoordinator(super.storage);

  Future<bool>? lastCleanupFuture;
  int? lastCleanupVersion;

  @override
  Future<bool> clearCredentials(int version) {
    lastCleanupVersion = version;
    lastCleanupFuture = null;

    final original = super.clearCredentials(version);
    lastCleanupFuture = original;

    return original;
  }
}

// Inherited ApiClient methods and interceptors use the effective getter.
class _TestApiClient extends ApiClient {
  _TestApiClient(super.tokenStorage, Dio dio)
    : coordinator = _ObservedCoordinator(tokenStorage),
      super(dio: dio);

  final _ObservedCoordinator coordinator;

  @override
  SessionTokenCoordinator get sessionTokens => coordinator;

  void disposeCoordinators() {
    coordinator.dispose();
    super.sessionTokens.dispose();
  }
}

typedef _ObserveFuture = void Function(Future<dynamic> operation);

class _ObservedAuthService extends AuthService {
  _ObservedAuthService(super.api, super.storage, this.observe);

  final _ObserveFuture observe;
  final remoteCalls = <LogoutCredentialSnapshot>[];

  int restorationCalls = 0;
  int resetCalls = 0;

  Object? remoteFailure;

  @override
  Future<RemoteLogoutResult> logoutRemotely(
    LogoutCredentialSnapshot credentials,
  ) {
    remoteCalls.add(credentials);

    final failure = remoteFailure;

    if (failure != null) {
      throw failure;
    }

    return super.logoutRemotely(credentials);
  }

  @override
  Future<SessionRestorationResult> restoreSession({required int version}) {
    restorationCalls++;
    return super.restoreSession(version: version);
  }

  @override
  Future<PasswordResetResult> confirmPasswordReset({
    required String uid,
    required String token,
    required String newPassword,
    required String newPasswordConfirm,
  }) {
    resetCalls++;

    final operation = super.confirmPasswordReset(
      uid: uid,
      token: token,
      newPassword: newPassword,
      newPasswordConfirm: newPasswordConfirm,
    );

    observe(operation);
    return operation;
  }
}

// Count UI entry-point invocations, while retaining production behaviour
// and the exact Futures returned by the superclass.
class _ObservedSessionController extends SessionController {
  _ObservedSessionController(super.authService, this.observe);

  final _ObserveFuture observe;

  int logoutInvocations = 0;
  int retryInvocations = 0;
  int loginInvocations = 0;

  // This harness tests Logout, not Profile's automatic server refresh.
  // Opening the Profile tab normally initiates a GET /me on the next frame.
  // Under WidgetTester's FakeAsync clock that unrelated Dio request can
  // leave a pending zero-duration timer after the logout test is disposed.
  // Profile reload behavior is exercised by dedicated profile/session tests;
  // leave production ProfileScreen and SessionController unchanged.
  @override
  bool get canReloadProfile => false;

  @override
  Future<void> logout() {
    logoutInvocations++;

    final operation = super.logout();
    observe(operation);

    return operation;
  }

  @override
  Future<void> retryLogoutCleanup() {
    retryInvocations++;

    final operation = super.retryLogoutCleanup();
    observe(operation);

    return operation;
  }

  @override
  Future<bool> login({required String email, required String password}) {
    loginInvocations++;

    final operation = super.login(email: email, password: password);
    observe(operation);

    return operation;
  }

  @override
  Future<void> restoreSession() {
    final operation = super.restoreSession();
    observe(operation);

    return operation;
  }
}

class _Call {
  _Call(RequestOptions options, this.body)
    : method = options.method.toUpperCase(),
      path = options.uri.path,
      headers = Map<String, dynamic>.from(options.headers);

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Object? body;

  String? get authorization {
    final values = headers.entries
        .where((entry) => entry.key.toLowerCase() == 'authorization')
        .map((entry) => entry.value.toString())
        .toList();

    return values.isEmpty ? null : values.single;
  }
}

typedef _Responder = FutureOr<ResponseBody> Function(
  RequestOptions options,
  _Call call,
);

class _Adapter implements HttpClientAdapter {
  final calls = <_Call>[];

  late _Responder respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = <int>[];

    if (requestStream != null) {
      await for (final chunk in requestStream) {
        bytes.addAll(chunk);
      }
    }

    final Object? body = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));

    final call = _Call(options, body);
    calls.add(call);

    return await respond(options, call);
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness({String role = 'driver'})
    : accountA = _user(1, role),
      accountB = _user(2, 'provider') {
    dio = Dio(
      BaseOptions(
        baseUrl: ApiConfig.baseUrl,
        connectTimeout: ApiConfig.connectTimeout,
        receiveTimeout: ApiConfig.receiveTimeout,
        sendTimeout: ApiConfig.sendTimeout,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
      ),
    );

    adapter.respond = _reply;
    dio.httpClientAdapter = adapter;

    api = _TestApiClient(storage, dio);
    auth = _ObservedAuthService(api, storage, observe);
    session = _ObservedSessionController(auth, observe);

    expect(identical(api.sessionTokens, tokens), isTrue);
    expect(identical(auth.sessionTokens, tokens), isTrue);
    expect(identical(tokens.storage, storage), isTrue);

    api.setRuntimeRenewalCallback(({required int version}) {
      runtimeCallbacks++;

      return session.renewAuthenticatedSession(version: version);
    });
  }

  final storage = _MemoryStorage();
  final adapter = _Adapter();

  final Map<String, dynamic> accountA;
  final Map<String, dynamic> accountB;

  late final Dio dio;
  late final _TestApiClient api;
  late final _ObservedAuthService auth;
  late final _ObservedSessionController session;

  final _gates = <_Gate>[];
  final _drains = <Future<void>>[];
  final futureErrors = <Object>[];

  int runtimeCallbacks = 0;
  int logoutStatus = 200;

  DioExceptionType? logoutTransportFailure;
  DioExceptionType? identityTransportFailure;

  _Gate? pauseLogout;
  _Gate? pauseIdentity;
  _Gate? pauseReset;

  _ObservedCoordinator get tokens => api.coordinator;

  List<_Call> callsAt(String path) {
    return adapter.calls.where((call) => call.path == path).toList();
  }

  void observe(Future<dynamic> operation) {
    _drains.add(
      operation.then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          // Do not log or retain raw stack traces.
          // Tests explicitly verify expected errors.
          futureErrors.add(error);
        },
      ),
    );
  }

  _Gate gate(String label) {
    final value = _Gate(label);
    _gates.add(value);
    return value;
  }

  Future<void> waitFor(_Gate gate) {
    return gate.reached.timeout(
      _watchdog,
      onTimeout: () {
        throw StateError('Checkpoint not reached: ${gate.label}');
      },
    );
  }

  Future<void> drain() async {
    var consumed = 0;

    while (consumed < _drains.length) {
      final batch = _drains.skip(consumed).toList();
      consumed = _drains.length;

      await Future.wait<void>(batch).timeout(_watchdog);
    }
  }

  void releaseAll() {
    for (final gate in _gates) {
      gate.release();
    }
  }

  Future<void> loginA() async {
    final accepted = await session
        .login(email: accountA['email'] as String, password: _password)
        .timeout(_watchdog);

    expect(accepted, isTrue);
    expect(session.currentUser?.id, 1);
    expect(tokens.activeTokens?.validatedUserId, 1);
  }

  Future<void> loginB() async {
    final accepted = await session
        .login(email: accountB['email'] as String, password: _password)
        .timeout(_watchdog);

    expect(accepted, isTrue);
    expect(session.currentUser?.id, 2);
    expect(tokens.activeTokens?.validatedUserId, 2);
  }

  Future<void> waitForVerifiedLocalCleanup() async {
    final original = tokens.lastCleanupFuture;
    final version = tokens.version;

    if (original == null) {
      throw StateError('Logout cleanup has not started.');
    }

    expect(tokens.lastCleanupVersion, version);

    // The controller is already awaiting this exact Future.
    // This observer attaches later and adds no storage operation.
    expect(await original.timeout(_watchdog), isTrue);

    expect(identical(tokens.lastCleanupFuture, original), isTrue);
    expect(tokens.version, version);
    expect(storage.access, isNull);
    expect(storage.refresh, isNull);
    expect(storage.marker, isTrue);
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

  Future<ResponseBody> _reply(RequestOptions options, _Call call) async {
    if (call.method == 'POST' && call.path == ApiConfig.loginEndpoint) {
      final body = call.body as Map;
      final isB = body['email'] == accountB['email'];

      return _json(200, {
        'access': isB ? _accessB : _accessA,
        'refresh': isB ? _refreshB : _refreshA,
        'user': isB ? accountB : accountA,
      });
    }

    if (call.method == 'GET' && call.path == ApiConfig.meEndpoint) {
      final failure = identityTransportFailure;
      final pause = pauseIdentity;
      final isB = call.authorization == 'Bearer $_accessB';

      if (call.authorization != 'Bearer $_accessA' && !isB) {
        return _json(401, {'detail': 'Fictional access rejected.'});
      }

      final profile = Map<String, dynamic>.from(isB ? accountB : accountA);

      if (pause != null) {
        await pause.pause();
      }

      if (failure != null) {
        throw DioException(
          requestOptions: options,
          type: failure,
          error: StateError(_privateText),
        );
      }

      return _json(200, profile);
    }

    if (call.method == 'POST' && call.path == ApiConfig.logoutEndpoint) {
      final status = logoutStatus;
      final failure = logoutTransportFailure;
      final pause = pauseLogout;

      if (pause != null) {
        await pause.pause();
      }

      if (failure != null) {
        throw DioException(
          requestOptions: options,
          type: failure,
          error: StateError(_privateText),
        );
      }

      return _json(status, {
        'detail': '$_privateText $_accessA $_refreshA',
        'refresh': [_refreshA],
      });
    }

    if (call.method == 'POST' &&
        call.path == ApiConfig.passwordResetRequestEndpoint) {
      return _json(200, {
        'message':
            'If an account exists for this email, '
            'password-reset instructions have been sent.',
      });
    }

    if (call.method == 'POST' &&
        call.path == ApiConfig.passwordResetConfirmEndpoint) {
      final pause = pauseReset;

      if (pause != null) {
        await pause.pause();
      }

      return _json(200, {
        'message': 'Password reset successful. Please sign in.',
      });
    }

    // A token-refresh request is deliberately not implemented.
    // An unexpected renewal becomes a test failure through the
    // observed outcome/counter assertions, never a real network call.
    throw StateError('Unexpected fixture endpoint.');
  }

  void dispose() {
    session.dispose();
    dio.close(force: true);
    api.disposeCoordinators();
  }
}

// Run real Dio/storage Futures outside testWidgets FakeAsync.
// Rethrow failures outside runAsync so fixture assertion failures are
// not mistaken for a successful asynchronous callback.
Future<void> _real(WidgetTester tester, Future<void> Function() action) async {
  Object? failure;
  StackTrace? failureStack;

  await tester.runAsync(() async {
    try {
      await action();
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    }
  });

  if (failure != null) {
    Error.throwWithStackTrace(failure!, failureStack!);
  }
}

Future<void> _withHarness(
  WidgetTester tester,
  Future<void> Function(_Harness h) body, {
  String role = 'driver',
  bool authenticated = true,
  Size? surfaceSize,
  double textScale = 1,
  List<Matcher> expectedFutureErrors = const [],
}) async {
  _Harness? allocated;

  try {
    if (surfaceSize != null) {
      await tester.binding.setSurfaceSize(surfaceSize);
    }

    await _real(tester, () async {
      final h = _Harness(role: role);
      allocated = h;

      if (authenticated) {
        await h.loginA();
        await h.drain();
      }
    });

    final h = allocated!;

    await tester.pumpWidget(h.app(textScale: textScale));
    await tester.pump();

    await body(h);

    expect(tester.takeException(), isNull);
    expect(h.futureErrors, hasLength(expectedFutureErrors.length));

    for (var index = 0; index < expectedFutureErrors.length; index++) {
      expect(h.futureErrors[index], expectedFutureErrors[index]);
    }
  } finally {
    final h = allocated;

    try {
      if (h != null) {
        await _real(tester, () async {
          h.releaseAll();
          await h.drain();
        });
      }
    } finally {
      try {
        // Unmount providers before disposing their value-owned objects.
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        h?.dispose();

        if (surfaceSize != null) {
          await tester.binding.setSurfaceSize(null);
        }
      }
    }
  }
}

Future<void> _tapBackend(
  WidgetTester tester,
  Finder finder,
  Future<void> Function() checkpoint,
) async {
  await tester.ensureVisible(finder);

  await _real(tester, () async {
    await tester.tap(finder);
    await checkpoint();
  });

  await tester.pump();
}

Future<void> _openProfileForLogout(WidgetTester tester) async {
  if (_logout.evaluate().isEmpty) {
    await tester.tap(find.byKey(const Key('account_profile_button')));
    await tester.pump();
  }
  expect(_logout, findsOneWidget);
}

Future<void> _tapConfirmedLogoutBackend(
  WidgetTester tester,
  Future<void> Function() checkpoint,
) async {
  // Step 1: Tap Logout without starting authentication cleanup.
  await _openProfileForLogout(tester);
  await tester.ensureVisible(_logout);

  await _real(tester, () async {
    await tester.tap(_logout);
  });

  // Step 2: Render and verify the confirmation dialog.
  await tester.pump();

  expect(find.byKey(const Key('logout_confirmation_dialog')), findsOneWidget);

  // Step 3: Explicitly confirm the logout.
  await _real(tester, () async {
    await tester.tap(find.byKey(const Key('logout_confirm_button')));
  });

  // Allow the confirmation Future to continue.
  await tester.pump();

  // Step 4: Observe the original secure logout operation.
  await _real(tester, checkpoint);

  await tester.pump();
}

Future<void> _tapNavigation(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);

  // Used only for settled navigation, never a paused loading operation.
  await tester.pumpAndSettle();
}

Future<void> _logoutAndFinish(WidgetTester tester, _Harness h) {
  return _tapConfirmedLogoutBackend(tester, h.drain);
}

void _expectNoProtectedContent() {
  expect(find.byType(DriverHomeScreen), findsNothing);
  expect(find.byType(ProviderHomeScreen), findsNothing);
  expect(find.byType(AdminInfoScreen), findsNothing);

  expect(find.byKey(const Key('driver_home_content')), findsNothing);
  expect(find.byKey(const Key('provider_home_content')), findsNothing);
  expect(find.byKey(const Key('admin_info_content')), findsNothing);
  expect(find.byKey(const Key('unsupported_account_content')), findsNothing);

  expect(find.text('Welcome, fictional_user_1'), findsNothing);
  expect(find.text('Welcome, fictional_user_2'), findsNothing);
  expect(_logout, findsNothing);
}

void _expectRoleDestination(String role) {
  expect(role, isIn(const ['driver', 'provider']));

  final isDriver = role == 'driver';
  final prefix = isDriver ? 'driver_home' : 'provider_home';
  final otherPrefix = isDriver ? 'provider_home' : 'driver_home';
  final roleLabel = isDriver ? 'Driver' : 'Provider';

  expect(
    find.byType(isDriver ? DriverHomeScreen : ProviderHomeScreen),
    findsOneWidget,
  );
  expect(
    find.byType(isDriver ? ProviderHomeScreen : DriverHomeScreen),
    findsNothing,
  );

  for (final suffix in ['content', 'heading', 'welcome', 'account_type']) {
    expect(find.byKey(Key('${prefix}_$suffix')), findsOneWidget);
  }

  expect(find.text('$roleLabel Home'), findsOneWidget);
  expect(find.text('$roleLabel Account'), findsOneWidget);

  expect(find.byKey(Key('${otherPrefix}_content')), findsNothing);
  expect(find.byType(AdminInfoScreen), findsNothing);
  expect(find.byKey(const Key('admin_info_content')), findsNothing);
  expect(find.byKey(const Key('unsupported_account_content')), findsNothing);

  expect(find.byType(LoginScreen), findsNothing);
  expect(find.byType(StartupScreen), findsNothing);
  expect(_logout, findsNothing);
}

void _expectNoLoginNavigation() {
  expect(find.byType(LoginScreen), findsNothing);
  expect(find.byType(ForgotPasswordScreen), findsNothing);
  expect(find.byType(ResetPasswordScreen), findsNothing);
  expect(find.text('Sign In'), findsNothing);
  expect(find.text('Register'), findsNothing);
  expect(find.text('Forgot password?'), findsNothing);
  expect(find.byKey(const Key('session_startup_login')), findsNothing);
}

void _expectChecking(_Harness h) {
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.currentUser, isNull);
  expect(h.session.status, SessionStatus.checking);
  expect(h.session.isLoading, isTrue);

  expect(find.byType(StartupScreen), findsOneWidget);
  expect(find.text('Signing out…'), findsOneWidget);
  expect(find.text('Checking saved session...'), findsNothing);
  expect(find.byKey(const Key('session_startup_loading')), findsOneWidget);

  _expectNoProtectedContent();
  _expectNoLoginNavigation();
}

void _expectRecovery(_Harness h, SessionStatus status) {
  expect(h.session.status, status);
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.isLoading, isFalse);
  expect(h.session.canRetryLogoutCleanup, isTrue);
  expect(h.session.logoutResult!.localCleanupVerified, isFalse);

  expect(find.byType(StartupScreen), findsOneWidget);
  expect(find.text('Retry Device Cleanup'), findsOneWidget);
  expect(_retry, findsOneWidget);
  expect(find.byType(CircularProgressIndicator), findsNothing);

  _expectNoProtectedContent();
  _expectNoLoginNavigation();
}

void _expectLogin(_Harness h, {required bool confirmed}) {
  expect(h.session.status, SessionStatus.signedOut);
  expect(h.session.isAuthenticated, isFalse);
  expect(h.session.isLoading, isFalse);
  expect(h.session.canRetryLogoutCleanup, isFalse);

  expect(h.storage.access, isNull);
  expect(h.storage.refresh, isNull);
  expect(h.storage.marker, isTrue);

  expect(find.byType(LoginScreen), findsOneWidget);
  expect(_notice, findsOneWidget);
  expect(
    find.text(confirmed ? _confirmedNotice : _unconfirmedNotice),
    findsOneWidget,
  );
  expect(
    find.text(confirmed ? _unconfirmedNotice : _confirmedNotice),
    findsNothing,
  );

  _expectNoProtectedContent();
}

Future<void> _expectBackBlocked(WidgetTester tester, _Harness h) async {
  final route = ModalRoute.of(tester.element(find.byType(StartupScreen)))!;

  // Merely seeing the same root page after Back is insufficient:
  // a first route could otherwise bubble Back to the operating system.
  expect(route.popDisposition, RoutePopDisposition.doNotPop);

  expect(await tester.binding.handlePopRoute(), isTrue);
  await tester.pump();

  expect(find.byType(StartupScreen), findsOneWidget);
  expect(h.session.isAuthenticated, isFalse);
  _expectNoProtectedContent();
}

void _expectNoSecrets(Object? value) {
  final text = value.toString();

  for (final secret in _sensitiveValues) {
    expect(text, isNot(contains(secret)));
  }
}

void _expectPrivateUi(WidgetTester tester) {
  final visibleText = [
    for (final widget in tester.widgetList<Text>(find.byType(Text)))
      widget.data ?? widget.textSpan?.toPlainText() ?? '',
    for (final widget in tester.widgetList<RichText>(find.byType(RichText)))
      widget.text.toPlainText(),
  ].join('\n');

  _expectNoSecrets(visibleText);

  for (final internalText in [
    'StateError',
    'DioException',
    'Bad state:',
    'session_controller.dart',
    'auth_service.dart',
    '#0',
  ]) {
    expect(visibleText, isNot(contains(internalText)));
  }
}

class _Snapshot {
  _Snapshot(_Harness h)
    : user = h.session.currentUser,
      status = h.session.status,
      loading = h.session.isLoading,
      error = h.session.errorMessage,
      version = h.tokens.version,
      accepted = h.tokens.activeTokens,
      result = h.session.logoutResult,
      access = h.storage.access,
      refresh = h.storage.refresh,
      marker = h.storage.marker,
      clearCalls = h.storage.clearCalls,
      logoutCalls = h.session.logoutInvocations,
      retryCalls = h.session.retryInvocations,
      networkCalls = h.adapter.calls.length;

  final Object? user;
  final SessionStatus status;
  final bool loading;
  final String? error;
  final int version;
  final SessionTokenPair? accepted;
  final SessionLogoutResult? result;
  final String? access;
  final String? refresh;
  final bool marker;
  final int clearCalls;
  final int logoutCalls;
  final int retryCalls;
  final int networkCalls;

  void expectUnchanged(_Harness h) {
    expect(h.session.currentUser, same(user));
    expect(h.session.status, status);
    expect(h.session.isLoading, loading);
    expect(h.session.errorMessage, error);
    expect(h.tokens.version, version);
    expect(h.tokens.activeTokens, same(accepted));
    expect(h.session.logoutResult, same(result));
    expect(h.storage.access, access);
    expect(h.storage.refresh, refresh);
    expect(h.storage.marker, marker);
    expect(h.storage.clearCalls, clearCalls);
    expect(h.session.logoutInvocations, logoutCalls);
    expect(h.session.retryInvocations, retryCalls);
    expect(h.adapter.calls.length, networkCalls);
  }
}

void main() {
  group('Shared Driver and Provider Logout UI', () {
    testWidgets('Confirmed logout notice disappears after four seconds', (
      tester,
    ) async {
      await _withHarness(tester, (h) async {
        await _logoutAndFinish(tester, h);
        _expectLogin(h, confirmed: true);

        await tester.pump(const Duration(seconds: 4));

        expect(_notice, findsNothing);
        expect(find.text(_confirmedNotice), findsNothing);
        expect(find.byType(LoginScreen), findsOneWidget);
        expect(h.session.status, SessionStatus.signedOut);
        expect(h.session.logoutInvocations, 1);
      });
    });

    testWidgets('Unconfirmed server logout warning stays visible', (
      tester,
    ) async {
      await _withHarness(tester, (h) async {
        h.logoutStatus = 500;
        await _logoutAndFinish(tester, h);
        _expectLogin(h, confirmed: false);

        await tester.pump(const Duration(seconds: 6));

        _expectLogin(h, confirmed: false);
        expect(h.session.logoutInvocations, 1);
      });
    });

    for (final role in ['driver', 'provider']) {
      testWidgets('$role sees accessible shared Logout action', (tester) async {
        await _withHarness(tester, (h) async {
          final semantics = tester.ensureSemantics();

          try {
            await tester.pump();

            _expectRoleDestination(role);
            expect(find.text('Welcome, fictional_user_1'), findsOneWidget);
            await _openProfileForLogout(tester);
            await tester.ensureVisible(_logout);
            await tester.pump();
            expect(find.text('Logout'), findsOneWidget);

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

            await _logoutAndFinish(tester, h);

            _expectLogin(h, confirmed: true);
            expect(h.session.logoutInvocations, 1);
            expect(h.auth.remoteCalls, hasLength(1));
            expect(h.auth.remoteCalls.single.userId, 1);
            expect(h.storage.clearCalls, 1);
          } finally {
            semantics.dispose();
          }
        }, role: role);
      });
    }

    testWidgets('Logout and recovery fit a narrow screen with 2x text', (
      tester,
    ) async {
      await _withHarness(
        tester,
        (h) async {
          await _openProfileForLogout(tester);
          expect(_logout, findsOneWidget);
          expect(tester.takeException(), isNull);

          h.storage.leaveRefresh = true;

          await _logoutAndFinish(tester, h);

          _expectRecovery(h, SessionStatus.suppressed);
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(_retry);
          expect(tester.getSize(_retry).height, greaterThanOrEqualTo(48));

          await _expectBackBlocked(tester, h);
        },
        surfaceSize: const Size(320, 700),
        textScale: 2,
      );
    });

    testWidgets('post-logout Login has no overflow at 320px and 2x text', (
      tester,
    ) async {
      await _withHarness(
        tester,
        (h) async {
          await _logoutAndFinish(tester, h);
          _expectLogin(h, confirmed: true);

          // Guard against narrow-screen overflow regressions in the Login UI.
          expect(tester.takeException(), isNull);
        },
        surfaceSize: const Size(320, 700),
        textScale: 2,
      );
    });
  });

  group('Logout processing and Back protection', () {
    testWidgets(
      'Logout hides protected content and blocks duplicates and Back',
      (tester) async {
        await _withHarness(tester, (h) async {
          late _Gate deletion;
          late _Gate remote;

          await _real(tester, () async {
            deletion = h.gate('local deletion');
            remote = h.gate('remote logout');
            h.storage.pauseClear = deletion;
            h.pauseLogout = remote;
          });

          await _openProfileForLogout(tester);
          final staleTap = tester.widget<TextButton>(_logout).onPressed!;
          final version = h.tokens.version;

          await _tapConfirmedLogoutBackend(tester, () async {
            await h.waitFor(deletion);
            await h.waitFor(remote);
          });

          _expectChecking(h);
          expect(h.tokens.version, version + 1);
          expect(h.storage.marker, isTrue);

          await _real(tester, () async {
            staleTap();
            staleTap();
          });

          await tester.pump();

          expect(h.session.logoutInvocations, 1);
          expect(h.auth.remoteCalls, hasLength(1));
          expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));

          await _expectBackBlocked(tester, h);

          await _real(tester, () async {
            deletion.release();
            remote.release();
            await h.drain();
          });

          await tester.pump();

          _expectLogin(h, confirmed: true);

          expect(h.storage.clearCalls, 1);
          expect(h.runtimeCallbacks, 0);
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);

          final wire = h.callsAt(ApiConfig.logoutEndpoint).single;
          expect(wire.method, 'POST');
          expect(wire.authorization, 'Bearer $_accessA');
          expect(wire.body, {'refresh': _refreshA});

          final route = ModalRoute.of(
            tester.element(find.byType(LoginScreen)),
          )!;

          expect(route.isFirst, isTrue);
          expect(
            Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
            isFalse,
          );

          await tester.binding.handlePopRoute();
          await tester.pump();

          _expectLogin(h, confirmed: true);
        });
      },
    );
  });

  group('Confirmed and unconfirmed remote results', () {
    final httpOutcomes = <int, RemoteLogoutOutcome>{
      400: RemoteLogoutOutcome.rejected,
      401: RemoteLogoutOutcome.rejected,
      403: RemoteLogoutOutcome.rejected,
      429: RemoteLogoutOutcome.rejected,
      500: RemoteLogoutOutcome.uncertain,
      503: RemoteLogoutOutcome.uncertain,
    };

    for (final entry in httpOutcomes.entries) {
      testWidgets('HTTP ${entry.key} shows unconfirmed notice after cleanup', (
        tester,
      ) async {
        await _withHarness(tester, (h) async {
          h.logoutStatus = entry.key;

          await _logoutAndFinish(tester, h);

          _expectLogin(h, confirmed: false);

          final result = h.session.logoutResult!;

          expect(result.localCleanupVerified, isTrue);
          expect(result.remoteRevocationConfirmed, isFalse);
          expect(result.remoteResult!.outcome, entry.value);
          expect(result.remoteResult!.statusCode, entry.key);

          expect(h.storage.clearCalls, 1);
          expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
          expect(h.runtimeCallbacks, 0);

          _expectPrivateUi(tester);
        });
      });
    }

    for (final failure in [
      DioExceptionType.connectionError,
      DioExceptionType.receiveTimeout,
    ]) {
      testWidgets('${failure.name} still reaches locally signed-out Login', (
        tester,
      ) async {
        await _withHarness(tester, (h) async {
          h.logoutTransportFailure = failure;

          await _logoutAndFinish(tester, h);

          _expectLogin(h, confirmed: false);

          final remote = h.session.logoutResult!.remoteResult!;

          expect(remote.outcome, RemoteLogoutOutcome.uncertain);
          expect(remote.statusCode, isNull);
          expect(h.storage.clearCalls, 1);
          expect(h.auth.remoteCalls, hasLength(1));
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        });
      });
    }
  });

  group('Local cleanup recovery UI', () {
    final failures = <String, void Function(_MemoryStorage)>{
      'verified leftover credentials': (storage) {
        storage.leaveRefresh = true;
      },
      'suppression write failure': (storage) {
        storage.failSuppressionWrites = true;
      },
      'deletion failure': (storage) {
        storage.failRefreshDeletion = true;
      },
      'verification read failure': (storage) {
        storage.failVerificationReads = true;
      },
      'error after both deletions': (storage) {
        storage.throwAfterDeletion = true;
      },
    };

    for (final entry in failures.entries) {
      testWidgets('${entry.key} exposes cleanup retry, never Login', (
        tester,
      ) async {
        await _withHarness(tester, (h) async {
          entry.value(h.storage);

          await _logoutAndFinish(tester, h);

          final status = h.storage.leaveRefresh
              ? SessionStatus.suppressed
              : SessionStatus.storageFailure;

          _expectRecovery(h, status);

          // Remote success cannot override an unverified local outcome.
          expect(h.session.logoutResult!.remoteRevocationConfirmed, isTrue);
          expect(find.text(_confirmedNotice), findsNothing);
          expect(h.session.logoutResult!.localCleanupVerified, isFalse);

          await _expectBackBlocked(tester, h);
          _expectPrivateUi(tester);
        });
      });
    }

    for (final storageFailure in [false, true]) {
      testWidgets(
        '${storageFailure ? 'storageFailure' : 'suppressed'} retry is local-only and single-flight',
        (tester) async {
          await _withHarness(tester, (h) async {
            if (storageFailure) {
              h.storage.throwAfterDeletion = true;
            } else {
              h.storage.leaveRefresh = true;
            }

            await _logoutAndFinish(tester, h);

            _expectRecovery(
              h,
              storageFailure
                  ? SessionStatus.storageFailure
                  : SessionStatus.suppressed,
            );

            final oldRetry = tester.widget<FilledButton>(_retry).onPressed!;
            final remoteResult = h.session.logoutResult!.remoteResult;
            final networkCalls = h.adapter.calls.length;
            final version = h.tokens.version;

            late _Gate deletion;

            await _real(tester, () async {
              deletion = h.gate('cleanup retry deletion');
              h.storage
                ..throwAfterDeletion = false
                ..leaveRefresh = false
                ..pauseClear = deletion;
            });

            await _tapBackend(tester, _retry, () async {
              await h.waitFor(deletion);
            });

            _expectChecking(h);

            await _real(tester, () async {
              oldRetry();
              oldRetry();
            });

            await tester.pump();

            expect(h.session.retryInvocations, 1);
            expect(h.storage.clearCalls, 2);
            expect(h.auth.remoteCalls, hasLength(1));
            expect(h.adapter.calls.length, networkCalls);

            await _expectBackBlocked(tester, h);

            await _real(tester, () async {
              deletion.release();
              await h.drain();
            });

            await tester.pump();

            _expectLogin(h, confirmed: true);

            expect(h.tokens.version, version);
            expect(h.storage.clearCalls, 2);
            expect(h.adapter.calls.length, networkCalls);
            expect(h.session.logoutResult!.remoteResult, same(remoteResult));
          });
        },
      );
    }

    testWidgets(
      'failed retry remains recovery and stale retry cannot affect newer results',
      (tester) async {
        await _withHarness(tester, (h) async {
          h.storage.leaveRefresh = true;

          await _logoutAndFinish(tester, h);
          _expectRecovery(h, SessionStatus.suppressed);

          final oldRetry = tester.widget<FilledButton>(_retry).onPressed!;
          final firstResult = h.session.logoutResult;

          // Leave the failure active: the current retry must fail safely.
          await _tapBackend(tester, _retry, h.drain);

          _expectRecovery(h, SessionStatus.suppressed);

          expect(h.session.logoutResult, isNot(same(firstResult)));
          expect(h.session.retryInvocations, 1);
          expect(h.storage.clearCalls, 2);

          final newerRecovery = _Snapshot(h);

          // The first result's callback must not retry the second result.
          await _real(tester, () async {
            oldRetry();
            await h.drain();
          });

          await tester.pump();

          newerRecovery.expectUnchanged(h);

          // Recover using the currently displayed action.
          h.storage.leaveRefresh = false;

          await _tapBackend(tester, _retry, h.drain);
          _expectLogin(h, confirmed: true);

          await _real(tester, () async {
            await h.loginB();
            await h.drain();
          });

          await tester.pump();

          final accountB = _Snapshot(h);

          await _real(tester, () async {
            oldRetry();
            await h.drain();
          });

          await tester.pump();

          accountB.expectUnchanged(h);
          _expectRoleDestination('provider');
          expect(find.text('Welcome, fictional_user_2'), findsOneWidget);
          expect(h.auth.remoteCalls, hasLength(1));
        });
      },
    );
  });

  group('Account isolation and safe error handling', () {
    testWidgets('late A logout and stale A button cannot alter Account B UI', (
      tester,
    ) async {
      await _withHarness(tester, (h) async {
        await _openProfileForLogout(tester);
        final staleLogout = tester.widget<TextButton>(_logout).onPressed!;

        late _Gate remote;

        await _real(tester, () async {
          remote = h.gate('delayed Account A logout');
          h.pauseLogout = remote;
        });

        await _tapConfirmedLogoutBackend(tester, () async {
          await h.waitFor(remote);
          await h.waitForVerifiedLocalCleanup();
        });

        _expectChecking(h);

        // Deliberately establish B through the controller only after
        // verified local cleanup. No bare external lifecycle change.
        await _real(tester, () async {
          h.session.showLogin();
          await h.loginB();
        });

        await tester.pump();

        _expectRoleDestination('provider');
        expect(find.text('Welcome, fictional_user_2'), findsOneWidget);

        final before = _Snapshot(h);

        await _real(tester, () async {
          // Only the expected-user guard can reject this stale A
          // callback while B is authenticated and not loading.
          staleLogout();

          remote.release();
          await h.drain();
        });

        await tester.pump();

        before.expectUnchanged(h);

        _expectRoleDestination('provider');
        expect(find.text('Welcome, fictional_user_2'), findsOneWidget);
        expect(_logout, findsNothing);
        expect(_notice, findsNothing);
        expect(h.auth.remoteCalls.single.userId, 1);

        final sent = h.callsAt(ApiConfig.logoutEndpoint).single;
        expect(sent.authorization, 'Bearer $_accessA');
        expect(sent.body, {'refresh': _refreshA});
      }, expectedFutureErrors: [isA<ObsoleteSessionOperation>()]);
    });

    testWidgets('programming Error is caught without leaking private details', (
      tester,
    ) async {
      await _withHarness(
        tester,
        (h) async {
          final logs = <String>[];
          final originalDebugPrint = debugPrint;

          debugPrint = (String? message, {int? wrapWidth}) {
            logs.add(message ?? '');
          };

          try {
            h.auth.remoteFailure = StateError(
              '$_privateText $_accessA $_refreshA',
            );

            await _logoutAndFinish(tester, h);

            _expectLogin(h, confirmed: false);

            expect(h.storage.clearCalls, 1);
            expect(h.session.logoutResult!.remoteResult, isNull);
            expect(h.auth.remoteCalls, hasLength(1));

            _expectPrivateUi(tester);
            _expectNoSecrets(logs.join('\n'));
            _expectNoSecrets(h.futureErrors.single);

            expect(tester.takeException(), isNull);
          } finally {
            debugPrint = originalDebugPrint;
          }
        },
        expectedFutureErrors: [
          isA<StateError>().having(
            (error) => error.message,
            'sanitized message',
            'An internal sign-out error occurred. '
                'Device cleanup was still attempted.',
          ),
        ],
      );
    });
  });

  group('Existing startup and authentication workflows', () {
    testWidgets('ordinary restoration retains its checking wording', (
      tester,
    ) async {
      await _withHarness(tester, (h) async {
        late _Gate identity;

        await _real(tester, () async {
          h.storage
            ..access = _accessA
            ..refresh = _refreshA;

          identity = h.gate('startup identity validation');
          h.pauseIdentity = identity;

          unawaited(h.session.restoreSession());
          await h.waitFor(identity);
        });

        await tester.pump();

        expect(find.text('Checking saved session...'), findsOneWidget);
        expect(find.text('Signing out…'), findsNothing);
        expect(find.byType(LoginScreen), findsNothing);
        _expectNoProtectedContent();

        await _real(tester, () async {
          identity.release();
          await h.drain();
        });

        await tester.pump();

        _expectRoleDestination('driver');
        expect(find.text('Welcome, fictional_user_1'), findsOneWidget);
        expect(h.auth.restorationCalls, 1);
        expect(h.auth.remoteCalls, isEmpty);
      }, authenticated: false);
    });

    testWidgets('ordinary restoration recovery still retries successfully', (
      tester,
    ) async {
      await _withHarness(tester, (h) async {
        await _real(tester, () async {
          h.storage
            ..access = _accessA
            ..refresh = _refreshA;

          h.identityTransportFailure = DioExceptionType.connectionError;

          await h.session.restoreSession();
          await h.drain();
        });

        await tester.pump();

        expect(h.session.status, SessionStatus.temporaryFailure);
        expect(find.text('Retry Session Check'), findsOneWidget);
        expect(find.text('Use Login Instead'), findsOneWidget);
        expect(find.text('Retry Device Cleanup'), findsNothing);
        _expectNoProtectedContent();

        h.identityTransportFailure = null;

        await _tapBackend(tester, _retry, h.drain);

        _expectRoleDestination('driver');
        expect(find.text('Welcome, fictional_user_1'), findsOneWidget);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.auth.restorationCalls, 2);
        expect(h.storage.clearCalls, 0);
        expect(h.auth.remoteCalls, isEmpty);
      }, authenticated: false);
    });

    testWidgets('Login works after verified Logout', (tester) async {
      await _withHarness(tester, (h) async {
        await _logoutAndFinish(tester, h);
        _expectLogin(h, confirmed: true);

        final fields = find.descendant(
          of: find.byType(LoginScreen),
          matching: find.byType(TextFormField),
        );

        await tester.enterText(fields.at(0), h.accountA['email'] as String);
        await tester.enterText(fields.at(1), _password);

        await _tapBackend(
          tester,
          find.widgetWithText(FilledButton, 'Sign In'),
          h.drain,
        );

        _expectRoleDestination('driver');
        expect(find.text('Welcome, fictional_user_1'), findsOneWidget);
        expect(h.session.isAuthenticated, isTrue);
        expect(h.session.loginInvocations, 2);
        expect(h.callsAt(ApiConfig.loginEndpoint), hasLength(2));
        expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
        expect(_notice, findsNothing);
      });
    });

    testWidgets(
      'Forgot and Reset navigation preserve busy Back restrictions after Logout',
      (tester) async {
        await _withHarness(tester, (h) async {
          await _logoutAndFinish(tester, h);
          _expectLogin(h, confirmed: true);

          await _tapNavigation(
            tester,
            find.byKey(const Key('login_forgot_password_button')),
          );

          expect(find.byType(ForgotPasswordScreen), findsOneWidget);

          await _tapNavigation(
            tester,
            find.byKey(const Key('forgot_password_existing_details_button')),
          );

          expect(find.byType(ResetPasswordScreen), findsOneWidget);

          const values = {
            'uid': 'fictional-reset-uid',
            'token': 'fictional-reset-token',
            'new_password': 'fictional-reset-passphrase',
            'new_password_confirm': 'fictional-reset-passphrase',
          };

          for (final entry in values.entries) {
            final field = find.byKey(Key('reset_${entry.key}_field'));
            await tester.ensureVisible(field);
            await tester.enterText(field, entry.value);
            await tester.pump();
          }

          final submit = find.byKey(const Key('reset_submit_button'));
          await tester.ensureVisible(submit);

          final staleSubmit = tester.widget<FilledButton>(submit).onPressed!;

          late _Gate reset;

          await _real(tester, () async {
            reset = h.gate('password reset confirmation');
            h.pauseReset = reset;
          });

          await _tapBackend(tester, submit, () async {
            await h.waitFor(reset);
          });

          expect(h.auth.resetCalls, 1);
          expect(h.session.isAuthenticated, isFalse);
          expect(tester.widget<FilledButton>(submit).onPressed, isNull);

          final resetRoute = ModalRoute.of(
            tester.element(find.byType(ResetPasswordScreen)),
          )!;

          expect(resetRoute.popDisposition, RoutePopDisposition.doNotPop);

          await tester.binding.handlePopRoute();
          await tester.pump();

          expect(find.byType(ResetPasswordScreen), findsOneWidget);

          await _real(tester, () async {
            staleSubmit();
          });

          await tester.pump();
          expect(h.auth.resetCalls, 1);

          await _real(tester, () async {
            reset.release();
            await h.drain();
          });

          await tester.pump();

          expect(find.byKey(const Key('reset_success_state')), findsOneWidget);
          expect(h.session.isAuthenticated, isFalse);

          await _tapNavigation(
            tester,
            find.byKey(const Key('reset_continue_button')),
          );

          expect(find.byType(LoginScreen), findsOneWidget);
          expect(find.byType(ResetPasswordScreen), findsNothing);
          expect(find.byType(ForgotPasswordScreen), findsNothing);
          expect(h.session.isAuthenticated, isFalse);

          expect(
            h.callsAt(ApiConfig.passwordResetConfirmEndpoint),
            hasLength(1),
          );
          expect(h.callsAt(ApiConfig.logoutEndpoint), hasLength(1));
          expect(h.callsAt(ApiConfig.tokenRefreshEndpoint), isEmpty);
        });
      },
    );
  });
}
