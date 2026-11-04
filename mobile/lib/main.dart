import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'config/app_theme.dart';
import 'screens/admin/admin_info_screen.dart';
import 'screens/auth/login_screen.dart';
import 'screens/driver/driver_home_screen.dart';
import 'screens/provider/provider_home_screen.dart';
import 'screens/shared/startup_screen.dart';
import 'services/api_client.dart';
import 'services/auth_service.dart';
import 'services/session_token_coordinator.dart';
import 'services/token_storage_service.dart';
import 'state/session_controller.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  const tokenStorage = TokenStorageService();
  final apiClient = ApiClient(tokenStorage);
  final authService = AuthService(apiClient, tokenStorage);
  final sessionController = SessionController(authService);

  apiClient.setRuntimeRenewalCallback(
    sessionController.renewAuthenticatedSession,
  );

  unawaited(sessionController.restoreSession());

  runApp(
    MultiProvider(
      providers: [
        Provider<AuthService>.value(value: authService),
        ChangeNotifierProvider<SessionController>(
          create: (_) => sessionController,
        ),
      ],
      child: const RoadAssistApp(),
    ),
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

    final roleContent = switch (user.role) {
      'driver' => DriverHomeScreen(username: user.username),
      'provider' => ProviderHomeScreen(username: user.username),
      'admin' => AdminInfoScreen(username: user.username),
      _ => _buildUnsupportedAccountContent(context),
    };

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
