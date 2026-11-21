import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:app_links/app_links.dart';

import 'config/app_theme.dart';
import 'widgets/role_header_chip.dart';
import 'screens/admin/admin_info_screen.dart';
import 'screens/auth/login_screen.dart';
import 'screens/driver/driver_home_screen.dart';
import 'screens/driver/my_vehicles_screen.dart';
import 'screens/driver/my_requests_screen.dart';
import 'screens/provider/provider_home_screen.dart';
import 'screens/shared/profile_screen.dart';
import 'screens/shared/logout_confirmation_dialog.dart';
import 'screens/shared/startup_screen.dart';
import 'screens/driver/diagnostic_questionnaire_screen.dart';
import 'services/diagnostic_service.dart';
import 'services/driver_location_service.dart';
import 'services/driver_requests_service.dart';
import 'services/api_client.dart';
import 'services/assistance_service.dart';
import 'services/auth_service.dart';
import 'services/profile_image_picker.dart';
import 'services/profile_service.dart';
import 'services/provider_workflow_service.dart';
import 'services/payment_return_links.dart';
import 'services/session_token_coordinator.dart';
import 'services/token_storage_service.dart';
import 'services/vehicle_service.dart';
import 'state/session_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  // Android browser return links are navigation hints, not proof of payment.
  // app_links delivers both cold-start and resumed-app links.
  final paymentReturnLinks = PaymentReturnLinks();
  AppLinks().uriLinkStream.listen(
    paymentReturnLinks.onUri,
    onError: (Object error, StackTrace stack) {
      // Manual My Requests navigation remains available on plugin failure.
    },
  );

  const tokenStorage = TokenStorageService();
  final apiClient = ApiClient(tokenStorage);
  final authService = AuthService(apiClient, tokenStorage);
  final profileService = ProfileService(apiClient);
  final vehicleService = VehicleService(apiClient);
  final diagnosticService = DiagnosticService(apiClient);
  final assistanceService = AssistanceService(apiClient);
  final driverLocationService = DriverLocationService();
  final driverRequestsService = DriverRequestsService(apiClient);
  final providerWorkflowService = ProviderWorkflowService(apiClient);

  final sessionController = SessionController(
    authService,
    profileService: profileService,
  );

  apiClient.setRuntimeRenewalCallback(
    sessionController.renewAuthenticatedSession,
  );

  unawaited(sessionController.restoreSession());

  runApp(
    MultiProvider(
      providers: [
        createStartupGalleryPickerProvider(),
        Provider<AuthService>.value(value: authService),
        Provider<ProfileService>.value(value: profileService),
        Provider<VehicleService>.value(value: vehicleService),
        Provider<DiagnosticService>.value(value: diagnosticService),
        Provider<AssistanceService>.value(value: assistanceService),
        Provider<DriverLocationService>.value(value: driverLocationService),
        Provider<DriverRequestsService>.value(value: driverRequestsService),
        ChangeNotifierProvider<PaymentReturnLinks>.value(
          value: paymentReturnLinks,
        ),
        Provider<ProviderWorkflowService>.value(value: providerWorkflowService),
        ChangeNotifierProvider<SessionController>(
          create: (_) => sessionController,
        ),
      ],
      child: const RoadAssistApp(),
    ),
  );
}

/// Creates the application-owned gallery picker provider.
///
/// The optional factory supports isolated tests. It must return a fresh
/// picker whose lifetime is owned by this provider. Callers must not
/// separately dispose it or reuse it in another provider.
///
/// Creating this provider widget does not start recovery. Mounting it
/// does, eagerly, before descendants can obtain the picker.
Provider<ProfileImagePicker> createStartupGalleryPickerProvider({
  ProfileImagePicker Function()? createPicker,
}) {
  return Provider<ProfileImagePicker>(
    lazy: false,
    create: (_) {
      final picker = createPicker?.call() ?? ProfileImagePicker();

      // Discard interrupted Android gallery selections.
      // Never attach recovered files to an authenticated account.
      unawaited(picker.discardInterruptedSelection());

      return picker;
    },
    dispose: (_, picker) => picker.dispose(),
  );
}

class RoadAssistApp extends StatelessWidget {
  const RoadAssistApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RoadAssist',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      home: const SessionGate(),
    );
  }
}

class SessionGate extends StatelessWidget {
  const SessionGate({super.key});

  // Prevent rapid taps from stacking confirmation dialogs for one session.
  static final Set<SessionController> _confirmingLogoutSessions = {};

  bool _isRecoveryStatus(SessionStatus status) {
    return status == SessionStatus.temporaryFailure ||
        status == SessionStatus.storageFailure ||
        status == SessionStatus.suppressed;
  }

  Future<void> _handleLogout(
    SessionController session, {
    required Object expectedUser,
  }) async {
    if (!session.isAuthenticated ||
        !identical(session.currentUser, expectedUser) ||
        session.isLoading ||
        session.isLoggingOut) {
      return;
    }

    try {
      // Authentication is invalidated synchronously in logout().
      await session.logout();
    } on ObsoleteSessionOperation {
      // Another lifecycle owns the session.
    } catch (_) {
      // Keep the controller's sanitized outcome visible.
      // Never display or log raw exceptions or credentials.
    }
  }

  Future<void> _confirmAndHandleLogout(
    BuildContext context,
    SessionController session, {
    required Object expectedUser,
  }) async {
    // The confirmation is presentation only; actual logout and its existing
    // secure-cleanup rules remain owned by _handleLogout and SessionController.
    if (!session.isAuthenticated ||
        !identical(session.currentUser, expectedUser) ||
        session.isLoading ||
        session.isLoggingOut) {
      return;
    }

    if (!_confirmingLogoutSessions.add(session)) return;
    try {
      final confirmed = await showLogoutConfirmationDialog(context);
      if (!context.mounted || !confirmed) return;

      // Re-check account identity after the async dialog. A different account
      // must never be logged out by an old confirmation.
      await _handleLogout(session, expectedUser: expectedUser);
    } finally {
      _confirmingLogoutSessions.remove(session);
    }
  }

  Future<void> _handleDeviceCleanupRetry(
    SessionController session, {
    required SessionLogoutResult expectedResult,
  }) async {
    if (session.isAuthenticated ||
        session.isLoading ||
        session.isLoggingOut ||
        !session.canRetryLogoutCleanup ||
        !identical(session.logoutResult, expectedResult)) {
      return;
    }

    try {
      await session.retryLogoutCleanup();
    } on ObsoleteSessionOperation {
      // Never retry against a newer lifecycle.
    } catch (_) {
      // Preserve the controller's safe recovery state.
    }
  }

  Future<void> _handleSessionRetry(SessionController session) async {
    if (session.isAuthenticated ||
        session.isLoading ||
        session.isLoggingOut ||
        session.canRetryLogoutCleanup) {
      return;
    }

    if (session.status != SessionStatus.temporaryFailure &&
        session.status != SessionStatus.storageFailure) {
      return;
    }

    try {
      await session.restoreSession();
    } on ObsoleteSessionOperation {
      // A newer session operation owns the result.
    } catch (_) {
      // Do not expose internal exception information.
    }
  }

  void _handleUseLogin(SessionController session) {
    if (session.isAuthenticated ||
        session.isLoading ||
        session.isLoggingOut ||
        session.canRetryLogoutCleanup ||
        !_isRecoveryStatus(session.status)) {
      return;
    }

    session.showLogin();
  }

  String _deviceCleanupMessage(SessionLogoutResult result) {
    if (result.localOutcome == LocalLogoutOutcome.credentialsRemain) {
      return 'Some saved sign-in data remains on this device. '
          'Automatic sign-in is blocked. '
          'Tap Retry Device Cleanup. '
          'You cannot sign in again until device cleanup is verified.';
    }

    return 'We could not verify device sign-out. '
        'Saved sign-in data may remain. '
        'Automatic sign-in is blocked in this running app, '
        'but protection after restarting the app could not be confirmed. '
        'Tap Retry Device Cleanup before closing the app.';
  }

  Widget _buildAuthenticatedContent(
    BuildContext context,
    SessionController session,
  ) {
    final user = session.currentUser!;

    final profileScope = session.captureProfileAccountScope();

    final homeContent = switch (user.role) {
      'driver' => DriverHomeScreen(username: user.username),
      'provider' => ProviderHomeScreen(
        username: user.username,
        service: context.read<ProviderWorkflowService?>(),
        isSessionCurrent: () =>
            profileScope != null &&
            session.isProfileAccountScopeCurrent(profileScope) &&
            session.currentUser?.role == 'provider' &&
            !session.isLoggingOut,
      ),
      'admin' => AdminInfoScreen(username: user.username),
      _ => _buildUnsupportedAccountContent(context),
    };

    // Drivers and Providers use their own fixed bottom navigation bars.
    // Administrators keep the existing general account shell.
    if (user.role == 'driver' && profileScope != null) {
      return _DriverNavigationShell(
        key: ObjectKey(profileScope),
        scope: profileScope,
        homeContent: homeContent,
        logoutEnabled: !session.isLoading && !session.isLoggingOut,
        onLogout: () => unawaited(
          _confirmAndHandleLogout(context, session, expectedUser: user),
        ),
      );
    }

    if (user.role == 'provider' && profileScope != null) {
      return _ProviderNavigationShell(
        key: ObjectKey(profileScope),
        scope: profileScope,
        logoutEnabled: !session.isLoading && !session.isLoggingOut,
        onLogout: () => unawaited(
          _confirmAndHandleLogout(context, session, expectedUser: user),
        ),
      );
    }

    final Widget roleContent = profileScope == null
        ? homeContent
        : _HomeProfileContent(
            key: ObjectKey(profileScope),
            scope: profileScope,
            homeContent: homeContent,
          );

    return Scaffold(
      appBar: AppBar(
        title: const Text('RoadAssist'),
        automaticallyImplyLeading: false,
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton.icon(
              key: const Key('authenticated_logout_button'),
              onPressed: session.isLoading || session.isLoggingOut
                  ? null
                  : () => unawaited(
                      _confirmAndHandleLogout(
                        context,
                        session,
                        expectedUser: user,
                      ),
                    ),
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 48),
                foregroundColor: Theme.of(context).colorScheme.onSurface,
                textStyle: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              icon: const Icon(Icons.logout),
              label: const Text('Logout'),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Center(
              child: KeyedSubtree(
                key: ValueKey<String>('authenticated:${user.id}:${user.role}'),
                child: roleContent,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUnsupportedAccountContent(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return ConstrainedBox(
      key: const Key('unsupported_account_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: ExcludeSemantics(
              child: Icon(Icons.help_outline, size: 48, color: colors.primary),
            ),
          ),
          const SizedBox(height: 24),
          Semantics(
            header: true,
            child: Text(
              'Account type not supported',
              key: const Key('unsupported_account_heading'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            'This account type is not supported in the mobile app. '
            'Please use Logout to sign out, then contact the administrator.',
            key: const Key('unsupported_account_message'),
            style: theme.textTheme.bodyLarge?.copyWith(color: colors.onSurface),
          ),
        ],
      ),
    );
  }

  Widget _buildContent(BuildContext context, SessionController session) {
    if (session.status == SessionStatus.checking) {
      return StartupScreen(
        message: session.isLoggingOut
            ? 'Signing out…'
            : 'Checking saved session...',
        isChecking: true,
      );
    }

    final logoutResult = session.logoutResult;

    if (session.canRetryLogoutCleanup && logoutResult != null) {
      return StartupScreen(
        message: _deviceCleanupMessage(logoutResult),
        retryLabel: 'Retry Device Cleanup',
        onRetry: () => unawaited(
          _handleDeviceCleanupRetry(session, expectedResult: logoutResult),
        ),
      );
    }

    if (_isRecoveryStatus(session.status)) {
      return StartupScreen(
        message:
            session.errorMessage ??
            'The saved session could not be checked safely.',
        onRetry: session.status == SessionStatus.suppressed
            ? null
            : () => unawaited(_handleSessionRetry(session)),
        onUseLogin: () => _handleUseLogin(session),
      );
    }

    if (!session.isAuthenticated) {
      return const LoginScreen();
    }

    return _buildAuthenticatedContent(context, session);
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();

    final blockBack = session.isLoggingOut || session.canRetryLogoutCleanup;

    return PopScope(canPop: !blockBack, child: _buildContent(context, session));
  }
}

enum _AccountDestination { home, vehicles, profile, diagnostics }

/// Presentation-only destination selection for one accepted account scope.
///
/// No Navigator routes, authentication operations, API calls or additional
/// Scaffold are created here.
class _HomeProfileContent extends StatefulWidget {
  const _HomeProfileContent({
    required this.scope,
    required this.homeContent,
    super.key,
  });

  final ProfileAccountScope scope;
  final Widget homeContent;

  @override
  State<_HomeProfileContent> createState() => _HomeProfileContentState();
}

enum _DriverDestination { home, vehicles, requests, profile, diagnostics }

/// Display the existing secure logout callback in the Profile app bar only.
/// Confirmation and session cleanup remain owned by SessionGate.
Widget _profileLogoutAction(
  BuildContext context, {
  required VoidCallback onLogout,
  required bool enabled,
}) {
  // A compact muted red logout action, readable against the teal header.
  // Retain the existing callback, confirmation and secure cleanup.
  const logoutRed = Color(0xFFC4495E);
  const disabledRed = Color(0xFFAE9298);

  // At large system text sizes, show an accessible icon-only button so the
  // app title and logout action both remain visible on narrow phones.
  final compact = MediaQuery.sizeOf(context).width < 380 &&
      MediaQuery.textScalerOf(context).scale(16) >= 24;
  return Padding(
    padding: const EdgeInsets.only(right: 10),
    child: compact
        ? IconButton.filled(
            key: const Key('authenticated_logout_button'),
            tooltip: 'Logout',
            onPressed: enabled ? onLogout : null,
            style: IconButton.styleFrom(
              foregroundColor: Colors.white,
              backgroundColor: logoutRed,
              disabledForegroundColor: Colors.white70,
              disabledBackgroundColor: disabledRed,
              minimumSize: const Size(44, 44),
              elevation: 2,
              shadowColor: const Color(0x4DBE7180),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(11),
              ),
            ),
            icon: const Icon(Icons.logout_outlined, size: 20),
          )
        : TextButton.icon(
            key: const Key('authenticated_logout_button'),
            onPressed: enabled ? onLogout : null,
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
              backgroundColor: logoutRed,
              disabledForegroundColor: Colors.white70,
              disabledBackgroundColor: disabledRed,
              elevation: 2,
              shadowColor: const Color(0x4DBE7180),
              minimumSize: const Size(44, 40),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(11),
              ),
            ),
            icon: const Icon(Icons.logout_outlined, size: 17),
            label: const Text('Logout'),
          ),
  );
}

class _DriverNavigationShell extends StatefulWidget {
  const _DriverNavigationShell({
    required this.scope,
    required this.homeContent,
    required this.logoutEnabled,
    required this.onLogout,
    super.key,
  });

  final ProfileAccountScope scope;
  final Widget homeContent;
  final bool logoutEnabled;
  final VoidCallback onLogout;

  @override
  State<_DriverNavigationShell> createState() => _DriverNavigationShellState();
}

class _DriverNavigationShellState extends State<_DriverNavigationShell> {
  final ScrollController _scrollController = ScrollController();
  PaymentReturnLinks? _paymentReturnLinks;
  int? _returnedRequestId;
  int _returnRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Nullable provider allows existing isolated Flutter widget tests.
      _paymentReturnLinks = context.read<PaymentReturnLinks?>();
      _paymentReturnLinks?.addListener(_onPaymentReturn);
      _onPaymentReturn();
    });
  }

  void _onPaymentReturn() {
    final link = _paymentReturnLinks;
    final id = link?.pendingRequestId;
    if (!mounted || id == null || _requestsActionBusy) return;
    final session = context.read<SessionController>();
    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'driver' ||
        session.isLoggingOut) {
      return;
    }
    link!.consume(id);
    setState(() {
      _destination = _DriverDestination.requests;
      _homeRequestsTab = 2;
      _returnedRequestId = id;
      _returnRevision++;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
    });
  }

  _DriverDestination _destination = _DriverDestination.home;
  bool _diagnosticsOpened = false;
  bool _requestsActionBusy = false;
  int _homeRequestsTab = 0; // Quick action target; ordinary tab opens New.

  int get _selectedTab => switch (_destination) {
    _DriverDestination.home => 0,
    _DriverDestination.vehicles => 1,
    _DriverDestination.requests => 2,
    _DriverDestination.profile => 3,
    _DriverDestination.diagnostics => 0,
  };

  void _selectDestination(
    _DriverDestination destination, {
    int? requestsTab,
  }) {
    if (!mounted || _destination == destination) return;
    // Keep a driver action mounted until its one-shot POST and GET
    // reconciliation have settled. Logout still follows session rules.
    if (_requestsActionBusy && _destination == _DriverDestination.requests) {
      return;
    }

    final session = context.read<SessionController>();

    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'driver' ||
        session.isLoggingOut) {
      return;
    }

    FocusScope.of(context).unfocus();

    setState(() {
      if (destination == _DriverDestination.requests) {
        _homeRequestsTab = requestsTab ?? 0;
        // A previous browser-return hint must not override an explicit
        // Home shortcut's New/Active/Done destination.
        _returnedRequestId = null;
      }
      _destination = destination;

      if (destination == _DriverDestination.diagnostics) {
        _diagnosticsOpened = true;
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
    });
  }

  Widget _buildDriverContent(SessionController session) {
    return KeyedSubtree(
      key: ValueKey<String>('authenticated:${session.currentUser!.id}:driver'),
      child: ConstrainedBox(
        key: const Key('account_home_profile_content'),
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Keep the diagnostic screen mounted after its first opening.
            // Offstage retains saved reports and retry state.
            if (_diagnosticsOpened)
              Offstage(
                offstage: _destination != _DriverDestination.diagnostics,
                child: ExcludeFocus(
                  excluding: _destination != _DriverDestination.diagnostics,
                  child: TickerMode(
                    enabled: _destination == _DriverDestination.diagnostics,
                    child: DiagnosticQuestionnaireScreen(
                      key: ObjectKey(widget.scope),
                      scope: widget.scope,
                      visible: _destination == _DriverDestination.diagnostics,
                      onBackToHome: () =>
                          _selectDestination(_DriverDestination.home),
                      onOpenMyRequests: () =>
                          _selectDestination(_DriverDestination.requests),
                      onOpenMyRequestsTab: (tab) => _selectDestination(
                        _DriverDestination.requests,
                        requestsTab: tab,
                      ),
                    ),
                  ),
                ),
              ),

            if (_destination != _DriverDestination.diagnostics)
              switch (_destination) {
                _DriverDestination.home => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    widget.homeContent,
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      key: const Key('driver_report_breakdown_button'),
                      onPressed: () =>
                          _selectDestination(_DriverDestination.diagnostics),
                      icon: const Icon(Icons.report_problem_outlined),
                      label: const Text('Report a breakdown'),
                    ),
                    const SizedBox(height: 32),
                    Card(
                      key: const Key('driver_home_quick_access_card'),
                      margin: EdgeInsets.zero,
                      color: AppTheme.surfaceColor,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              'Quick access',
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 12),
                            LayoutBuilder(
                              builder: (context, constraints) {
                                // Only collapse on very narrow screens. The
                                // outer white card now uses 32px of padding;
                                // ordinary phones must retain a 2 x 2 grid.
                                final oneColumn = constraints.maxWidth < 280;
                                final tileWidth = oneColumn
                                    ? constraints.maxWidth
                                    : (constraints.maxWidth - 12) / 2;
                                return Wrap(
                                  spacing: 12,
                                  runSpacing: 12,
                                  children: [
                                    _driverHomeTile(
                                      width: tileWidth,
                                      key: const Key(
                                        'driver_home_requests_shortcut',
                                      ),
                                      icon: Icons.markunread_mailbox_outlined,
                                      label: 'New requests',
                                      color: const Color(0xFFE1F1FF),
                                      onTap: () => _selectDestination(
                                        _DriverDestination.requests,
                                        requestsTab: 0,
                                      ),
                                    ),
                                    _driverHomeTile(
                                      width: tileWidth,
                                      key: const Key(
                                        'driver_home_active_requests_shortcut',
                                      ),
                                      icon: Icons.build_circle_outlined,
                                      label: 'Active requests',
                                      color: const Color(0xFFDDF7F5),
                                      onTap: () => _selectDestination(
                                        _DriverDestination.requests,
                                        requestsTab: 1,
                                      ),
                                    ),
                                    _driverHomeTile(
                                      width: tileWidth,
                                      key: const Key(
                                        'driver_home_done_requests_shortcut',
                                      ),
                                      icon: Icons.task_alt_outlined,
                                      label: 'Done requests',
                                      color: const Color(0xFFE1F8E9),
                                      onTap: () => _selectDestination(
                                        _DriverDestination.requests,
                                        requestsTab: 2,
                                      ),
                                    ),
                                    _driverHomeTile(
                                      width: tileWidth,
                                      key: const Key(
                                        'driver_home_vehicles_shortcut',
                                      ),
                                      icon: Icons.directions_car_outlined,
                                      label: 'My vehicles',
                                      color: const Color(0xFFF0EAFF),
                                      onTap: () => _selectDestination(
                                        _DriverDestination.vehicles,
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                _DriverDestination.vehicles => MyVehiclesScreen(
                  key: const Key('account_vehicles_destination'),
                  scope: widget.scope,
                ),

                _DriverDestination.requests => MyRequestsScreen(
                  key: ObjectKey(widget.scope),
                  returnRequestId: _returnedRequestId,
                  returnRequestRevision: _returnRevision,
                  initialTab: _homeRequestsTab,
                  service: context.read<DriverRequestsService>(),
                  isSessionCurrent: () =>
                      session.isProfileAccountScopeCurrent(widget.scope) &&
                      session.currentUser?.role == 'driver' &&
                      !session.isLoggingOut,
                  onReportBreakdown: () =>
                      _selectDestination(_DriverDestination.diagnostics),
                  onBackToHome: () =>
                      _selectDestination(_DriverDestination.home),
                  onActionBusyChanged: (busy) {
                    if (mounted && _requestsActionBusy != busy) {
                      setState(() => _requestsActionBusy = busy);
                      if (!busy) {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _onPaymentReturn();
                        });
                      }
                    }
                  },
                ),

                _DriverDestination.profile => ProfileScreen(
                  key: const Key('account_profile_destination'),
                  scope: widget.scope,
                  onLogout: widget.onLogout,
                  logoutEnabled: widget.logoutEnabled,
                ),

                _DriverDestination.diagnostics => const SizedBox.shrink(),
              },
          ],
        ),
      ),
    );
  }

  // Visual shortcuts to existing destinations. No synthetic counts, extra
  // requests, or new service actions are introduced by these tiles.
  Widget _driverHomeTile({
    required double width,
    required Key key,
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return SizedBox(
      width: width,
      child: Material(
        color: color,
        borderRadius: BorderRadius.circular(18),
        elevation: AppTheme.homeTileElevation,
        shadowColor: AppTheme.authenticatedHeaderShadow,
        child: InkWell(
          key: key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Container(
            constraints: const BoxConstraints(minHeight: 100),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
            decoration: BoxDecoration(
              border: Border.all(color: const Color(0xFFABCAD9)),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: const Color(0xFF0B5D6B), size: 27),
                const SizedBox(height: 10),
                Text(
                  label,
                  textAlign: TextAlign.center,
                  softWrap: true,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: const Color(0xFF17373C),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _paymentReturnLinks?.removeListener(_onPaymentReturn);
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();

    // Never display content from an obsolete account session.
    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'driver') {
      return const SizedBox.shrink();
    }

    final content = Scaffold(
      appBar: AppBar(
        title: const Text(
          'RoadAssist',
          style: TextStyle(
            color: Color(0xFF123E59),
            fontWeight: FontWeight.w800,
          ),
        ),
        automaticallyImplyLeading: false,
        backgroundColor: AppTheme.authenticatedHeaderColor,
        flexibleSpace: const DecoratedBox(
          decoration: AppTheme.authenticatedHeaderDecoration,
        ),
        elevation: 2.5,
        scrolledUnderElevation: 2.5,
        shadowColor: AppTheme.authenticatedHeaderShadow,
        surfaceTintColor: Colors.transparent,
        actions: _destination == _DriverDestination.profile
            ? [
                _profileLogoutAction(
                  context,
                  onLogout: widget.onLogout,
                  enabled: widget.logoutEnabled,
                ),
              ]
            : const [RoleHeaderChip.driver()],
      ),

      body: DecoratedBox(
        decoration: AppTheme.pageGlow,
        child: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
          child: SingleChildScrollView(
            controller: _scrollController,
            padding: const EdgeInsets.all(24),
            child: Center(child: _buildDriverContent(session)),
          ),
        ),
      ),

      ),
      bottomNavigationBar: NavigationBar(
        key: const Key('account_home_profile_navigation'),
        selectedIndex: _selectedTab,
        onDestinationSelected: (index) {
          switch (index) {
            case 0:
              _selectDestination(_DriverDestination.home);
            case 1:
              _selectDestination(_DriverDestination.vehicles);
            case 2:
              _selectDestination(_DriverDestination.requests);
            case 3:
              _selectDestination(_DriverDestination.profile);
          }
        },
        destinations: const [
          NavigationDestination(
            key: Key('account_home_button'),
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: 'Home',
          ),
          NavigationDestination(
            key: Key('account_vehicles_button'),
            icon: Icon(Icons.directions_car_outlined),
            selectedIcon: Icon(Icons.directions_car),
            label: 'My Vehicles',
          ),
          NavigationDestination(
            key: Key('account_requests_button'),
            icon: Icon(Icons.receipt_long_outlined),
            selectedIcon: Icon(Icons.receipt_long),
            label: 'My Requests',
          ),
          NavigationDestination(
            key: Key('account_profile_button'),
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: 'Profile',
          ),
        ],
      ),
    );

    return PopScope<Object?>(
      // Android Back from ordinary tabs returns Home. My Requests and
      // diagnostics keep their own stepwise Back behaviour for expanded
      // details and in-progress workflows.
      canPop: _destination == _DriverDestination.home ||
          _destination == _DriverDestination.requests ||
          _destination == _DriverDestination.diagnostics,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop &&
            (_destination == _DriverDestination.vehicles ||
                _destination == _DriverDestination.profile)) {
          _selectDestination(_DriverDestination.home);
        }
      },
      child: content,
    );
  }
}

// Provider uses one four-tab NavigationBar: Home, Jobs, Garage, Profile.
// The garage controller stays mounted under Offstage for draft and action safety.
// SessionGate still owns secure logout; Profile presents its action.
enum _ProviderDestination { home, jobs, garage, profile }

class _ProviderNavigationShell extends StatefulWidget {
  const _ProviderNavigationShell({
    required this.scope,
    required this.logoutEnabled,
    required this.onLogout,
    super.key,
  });

  final ProfileAccountScope scope;
  final bool logoutEnabled;
  final VoidCallback onLogout;

  @override
  State<_ProviderNavigationShell> createState() =>
      _ProviderNavigationShellState();
}

class _ProviderNavigationShellState extends State<_ProviderNavigationShell> {
  final ScrollController _scrollController = ScrollController();
  _ProviderDestination _destination = _ProviderDestination.home;
  _ProviderDestination _lastWorkTab = _ProviderDestination.home;

  void _selectDestination(_ProviderDestination destination) {
    if (!mounted || _destination == destination) return;

    final session = context.read<SessionController>();
    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'provider' ||
        session.isLoggingOut) {
      return;
    }

    FocusScope.of(context).unfocus();
    setState(() {
      _destination = destination;
      if (destination != _ProviderDestination.profile) {
        _lastWorkTab = destination;
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'provider') {
      return const SizedBox.shrink();
    }

    final onProfile = _destination == _ProviderDestination.profile;
    final providerTab = switch (onProfile ? _lastWorkTab : _destination) {
      _ProviderDestination.home => 0,
      _ProviderDestination.jobs => 1,
      _ProviderDestination.garage => 2,
      _ProviderDestination.profile => 0,
    };

    final content = Scaffold(
      appBar: AppBar(
        title: const Text(
          'RoadAssist',
          style: TextStyle(
            color: Color(0xFF123E59),
            fontWeight: FontWeight.w800,
          ),
        ),
        automaticallyImplyLeading: false,
        backgroundColor: AppTheme.authenticatedHeaderColor,
        flexibleSpace: const DecoratedBox(
          decoration: AppTheme.authenticatedHeaderDecoration,
        ),
        elevation: 2.5,
        scrolledUnderElevation: 2.5,
        shadowColor: AppTheme.authenticatedHeaderShadow,
        surfaceTintColor: Colors.transparent,
        actions: onProfile
            ? [
                _profileLogoutAction(
                  context,
                  onLogout: widget.onLogout,
                  enabled: widget.logoutEnabled,
                ),
              ]
            : const [RoleHeaderChip.garage()],
      ),
      body: DecoratedBox(
        decoration: AppTheme.pageGlow,
        child: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
          child: SingleChildScrollView(
            controller: _scrollController,
            padding: const EdgeInsets.all(24),
            child: Center(
              child: KeyedSubtree(
                key: ValueKey<String>(
                  'authenticated:${session.currentUser!.id}:provider',
                ),
                child: ConstrainedBox(
                  key: const Key('account_home_profile_content'),
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Offstage(
                        offstage: onProfile,
                        child: ExcludeFocus(
                          excluding: onProfile,
                          child: TickerMode(
                            enabled: !onProfile,
                            child: ProviderHomeScreen(
                              username: session.currentUser!.username,
                              service: context.read<ProviderWorkflowService?>(),
                              selectedTab: providerTab,
                              onSelectTab: (index) {
                                switch (index) {
                                  case 0:
                                    _selectDestination(
                                      _ProviderDestination.home,
                                    );
                                  case 1:
                                    _selectDestination(
                                      _ProviderDestination.jobs,
                                    );
                                  case 2:
                                    _selectDestination(
                                      _ProviderDestination.garage,
                                    );
                                }
                              },
                              isSessionCurrent: () =>
                                  session.isProfileAccountScopeCurrent(
                                    widget.scope,
                                  ) &&
                                  session.currentUser?.role == 'provider' &&
                                  !session.isLoggingOut,
                            ),
                          ),
                        ),
                      ),
                      if (onProfile)
                        ProfileScreen(
                          key: const Key('account_profile_destination'),
                          scope: widget.scope,
                          onLogout: widget.onLogout,
                          logoutEnabled: widget.logoutEnabled,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      ),
      bottomNavigationBar: NavigationBar(
        key: const Key('account_home_profile_navigation'),
        selectedIndex: _destination.index,
        onDestinationSelected: (index) {
          switch (index) {
            case 0:
              _selectDestination(_ProviderDestination.home);
            case 1:
              _selectDestination(_ProviderDestination.jobs);
            case 2:
              _selectDestination(_ProviderDestination.garage);
            case 3:
              _selectDestination(_ProviderDestination.profile);
          }
        },
        destinations: const [
          NavigationDestination(
            key: Key('account_home_button'),
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: 'Home',
          ),
          NavigationDestination(
            key: Key('provider_jobs_button'),
            icon: Icon(Icons.assignment_outlined),
            selectedIcon: Icon(Icons.assignment),
            label: 'Jobs',
          ),
          NavigationDestination(
            key: Key('provider_garage_button'),
            icon: Icon(Icons.storefront_outlined),
            selectedIcon: Icon(Icons.storefront),
            label: 'Garage',
          ),
          NavigationDestination(
            key: Key('account_profile_button'),
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: 'Profile',
          ),
        ],
      ),
    );

    return PopScope<Object?>(
      // Android Back from Jobs, Garage or Profile returns to Home.
      // From Home, let the platform close the app normally.
      canPop: _destination == _ProviderDestination.home,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _destination != _ProviderDestination.home) {
          _selectDestination(_ProviderDestination.home);
        }
      },
      child: content,
    );
  }
}

class _HomeProfileContentState extends State<_HomeProfileContent> {
  _AccountDestination _destination = _AccountDestination.home;
  bool _diagnosticsOpened = false;

  void _selectDestination(_AccountDestination destination) {
    if (!mounted || destination == _destination) return;

    final session = context.read<SessionController>();
    final driverOnly =
        destination == _AccountDestination.vehicles ||
        destination == _AccountDestination.diagnostics;

    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        (driverOnly && session.currentUser?.role != 'driver')) {
      return;
    }

    if (_destination == _AccountDestination.diagnostics ||
        destination == _AccountDestination.diagnostics) {
      FocusScope.of(context).unfocus();
      final position = Scrollable.maybeOf(context)?.position;
      if (position != null && position.hasContentDimensions) {
        position.jumpTo(position.minScrollExtent);
      }
    }

    setState(() {
      _destination = destination;
      if (destination == _AccountDestination.diagnostics) {
        _diagnosticsOpened = true;
      }
    });
  }

  Widget _destinationButton({
    required BuildContext context,
    required _AccountDestination destination,
    required String label,
    required IconData icon,
    required Key buttonKey,
  }) {
    final colors = Theme.of(context).colorScheme;
    final selected = _destination == destination;

    return Semantics(
      selected: selected,
      child: OutlinedButton(
        key: buttonKey,
        onPressed: () => _selectDestination(destination),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 72),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          foregroundColor: selected
              ? colors.onPrimaryContainer
              : colors.onSurface,
          backgroundColor: selected ? colors.primaryContainer : colors.surface,
          side: BorderSide(
            color: selected ? colors.primary : colors.outlineVariant,
          ),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon),
            const SizedBox(height: 4),
            Text(label, textAlign: TextAlign.center, softWrap: true),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();

    // Fail closed while the parent gate reconciles a changed session.
    if (!session.isProfileAccountScopeCurrent(widget.scope)) {
      return const SizedBox.shrink();
    }

    return ConstrainedBox(
      key: const Key('account_home_profile_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final buttons = <Widget>[
                _destinationButton(
                  context: context,
                  destination: _AccountDestination.home,
                  label: 'Home',
                  icon: Icons.home_outlined,
                  buttonKey: const Key('account_home_button'),
                ),
                if (session.currentUser?.role == 'driver')
                  _destinationButton(
                    context: context,
                    destination: _AccountDestination.vehicles,
                    label: 'My Vehicles',
                    icon: Icons.directions_car_outlined,
                    buttonKey: const Key('account_vehicles_button'),
                  ),
                _destinationButton(
                  context: context,
                  destination: _AccountDestination.profile,
                  label: 'Profile',
                  icon: Icons.person_outline,
                  buttonKey: const Key('account_profile_button'),
                ),
              ];

              final scaledTextSize = MediaQuery.textScalerOf(context).scale(16);
              final useRow =
                  constraints.maxWidth >= 300 && scaledTextSize <= 20;
              final columns = useRow ? buttons.length : 1;
              final buttonWidth =
                  (constraints.maxWidth - 8 * (columns - 1)) / columns;

              return Wrap(
                key: const Key('account_home_profile_navigation'),
                spacing: 8,
                runSpacing: 12,
                children: [
                  for (final button in buttons)
                    SizedBox(width: buttonWidth, child: button),
                ],
              );
            },
          ),
          const SizedBox(height: 24),
          if (_diagnosticsOpened && session.currentUser?.role == 'driver')
            Offstage(
              offstage: _destination != _AccountDestination.diagnostics,
              child: ExcludeFocus(
                excluding: _destination != _AccountDestination.diagnostics,
                child: TickerMode(
                  enabled: _destination == _AccountDestination.diagnostics,
                  child: DiagnosticQuestionnaireScreen(
                    key: ObjectKey(widget.scope),
                    scope: widget.scope,
                    visible: _destination == _AccountDestination.diagnostics,
                    onBackToHome: () =>
                        _selectDestination(_AccountDestination.home),
                  ),
                ),
              ),
            ),
          if (_destination != _AccountDestination.diagnostics)
            switch (_destination) {
              _AccountDestination.home => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  widget.homeContent,
                  if (session.currentUser?.role == 'driver') ...[
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const Key('driver_report_breakdown_button'),
                      onPressed: () =>
                          _selectDestination(_AccountDestination.diagnostics),
                      child: const Text('Report a breakdown'),
                    ),
                  ],
                ],
              ),
              _AccountDestination.vehicles =>
                session.currentUser?.role == 'driver'
                    ? MyVehiclesScreen(
                        key: const Key('account_vehicles_destination'),
                        scope: widget.scope,
                      )
                    : widget.homeContent,
              _AccountDestination.profile => ProfileScreen(
                key: const Key('account_profile_destination'),
                scope: widget.scope,
              ),
              _AccountDestination.diagnostics => const SizedBox.shrink(),
            },
        ],
      ),
    );
  }
}
