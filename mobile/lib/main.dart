import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/app_theme.dart';
import 'screens/admin/admin_info_screen.dart';
import 'screens/auth/login_screen.dart';
import 'screens/driver/driver_home_screen.dart';
import 'screens/driver/my_vehicles_screen.dart';
import 'screens/provider/provider_home_screen.dart';
import 'screens/shared/profile_screen.dart';
import 'screens/shared/startup_screen.dart';
import 'services/api_client.dart';
import 'services/auth_service.dart';
import 'services/profile_image_picker.dart';
import 'services/profile_service.dart';
import 'services/session_token_coordinator.dart';
import 'services/token_storage_service.dart';
import 'services/vehicle_service.dart';
import 'state/session_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  const tokenStorage = TokenStorageService();
  final apiClient = ApiClient(tokenStorage);
  final authService = AuthService(apiClient, tokenStorage);
  final profileService = ProfileService(apiClient);
  final vehicleService = VehicleService(apiClient);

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

    final homeContent = switch (user.role) {
      'driver' => DriverHomeScreen(username: user.username),
      'provider' => ProviderHomeScreen(username: user.username),
      'admin' => AdminInfoScreen(username: user.username),
      _ => _buildUnsupportedAccountContent(context),
    };

    final profileScope = session.captureProfileAccountScope();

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
                  : () => unawaited(_handleLogout(session, expectedUser: user)),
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

enum _AccountDestination { home, vehicles, profile }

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

class _HomeProfileContentState extends State<_HomeProfileContent> {
  _AccountDestination _destination = _AccountDestination.home;

  void _selectDestination(_AccountDestination destination) {
    if (!mounted || destination == _destination) {
      return;
    }

    final session = context.read<SessionController>();

    // A captured callback must not act for an obsolete account session.
    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        (destination == _AccountDestination.vehicles &&
            session.currentUser?.role != 'driver')) {
      return;
    }

    setState(() {
      _destination = destination;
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
          switch (_destination) {
            _AccountDestination.home => widget.homeContent,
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
          },
        ],
      ),
    );
  }
}
