import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/user_model.dart';
import '../services/api_exception.dart';
import '../services/auth_service.dart';
import '../services/session_token_coordinator.dart';

enum LocalLogoutOutcome { cleared, credentialsRemain, storageFailure }

class SessionLogoutResult {
  const SessionLogoutResult({
    required this.localOutcome,
    required this.remoteAttempted,
    required this.remoteResult,
  });

  final LocalLogoutOutcome localOutcome;

  // False means no safely captured credentials were available.
  final bool remoteAttempted;

  // Null means there is no classified remote result.
  // It must never be interpreted as confirmed revocation.
  final RemoteLogoutResult? remoteResult;

  bool get localCleanupVerified => localOutcome == LocalLogoutOutcome.cleared;

  bool get remoteRevocationConfirmed => remoteResult?.isConfirmed == true;
}

class _LogoutOperation {
  _LogoutOperation({
    required this.attempt,
    required this.version,
    required this.remoteAttempted,
    this.remoteResult,
    this.internalFailure = false,
  });

  final int attempt;
  final int version;
  final bool remoteAttempted;

  final Completer<void> completion = Completer<void>();

  LocalLogoutOutcome? localOutcome;
  RemoteLogoutResult? remoteResult;
  SessionLogoutResult? result;

  bool internalFailure;
}

class SessionController extends ChangeNotifier {
  SessionController(AuthService authService)
    : _authService = authService,
      _tokens = authService.sessionTokens {
    _tokens.addListener(_onLifecycleChanged);
  }

  final AuthService _authService;
  final SessionTokenCoordinator _tokens;

  UserModel? _currentUser;
  SessionStatus _status = SessionStatus.signedOut;
  bool _isLoading = false;
  bool _disposed = false;
  String? _errorMessage;

  int _attempt = 0;
  int? _authenticatedVersion;
  _LogoutOperation? _logoutOperation;

  Future<void>? _runtimeRenewalFuture;
  int? _runtimeRenewalVersion;
  int? _runtimeRenewalUserId;

  UserModel? get currentUser => _currentUser;
  SessionStatus get status => _status;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;

  bool get isLoggingOut {
    final operation = _logoutOperation;

    return operation != null &&
        _ownsLogout(operation) &&
        !operation.completion.isCompleted;
  }

  SessionLogoutResult? get logoutResult {
    final operation = _logoutOperation;

    if (operation == null || !_ownsLogout(operation)) {
      return null;
    }

    return operation.result;
  }

  bool get canRetryLogoutCleanup {
    final result = logoutResult;

    return !isLoggingOut &&
        result != null &&
        result.localOutcome != LocalLogoutOutcome.cleared;
  }

  bool get isAuthenticated =>
      _currentUser != null &&
      _status == SessionStatus.authenticated &&
      _authenticatedVersion != null &&
      _tokens.isCurrent(_authenticatedVersion!);

  bool _canUseResult(int attempt, int version) {
    return !_disposed && attempt == _attempt && _tokens.isCurrent(version);
  }

  void _onLifecycleChanged() {
    if (_disposed || _currentUser == null) {
      return;
    }

    _currentUser = null;
    _authenticatedVersion = null;
    _status = SessionStatus.signedOut;

    notifyListeners();
  }

  Future<void> restoreSession() async {
    if (_isLoading || _disposed) {
      return;
    }

    if (canRetryLogoutCleanup) {
      await retryLogoutCleanup();
      return;
    }

    final attempt = ++_attempt;
    final version = _tokens.beginLifecycle();

    _isLoading = true;
    _currentUser = null;
    _authenticatedVersion = null;
    _errorMessage = null;
    _status = SessionStatus.checking;

    notifyListeners();

    try {
      final result = await _authService.restoreSession(version: version);

      if (!_canUseResult(attempt, version)) {
        return;
      }

      if (result.status == SessionStatus.authenticated && result.user == null) {
        throw StateError('A validated identity was not returned.');
      }

      _status = result.status;
      _currentUser = result.user;
      _errorMessage = result.message;

      _authenticatedVersion = result.status == SessionStatus.authenticated
          ? version
          : null;
    } on ObsoleteSessionOperation {
      // A newer authentication operation owns the session.
    } catch (_) {
      if (_canUseResult(attempt, version)) {
        _status = SessionStatus.temporaryFailure;
        _errorMessage =
            'The session check could not be completed. Please retry.';
      }
    } finally {
      _finishAttempt(attempt);
    }
  }

  Future<bool> login({required String email, required String password}) async {
    if (_isLoading || _disposed) {
      return false;
    }

    // Do not start a new login while the previous logout's
    // local credential cleanup is incomplete or unverified.
    final pendingLogout = _logoutOperation;

    if (pendingLogout != null &&
        _ownsLogout(pendingLogout) &&
        pendingLogout.localOutcome != LocalLogoutOutcome.cleared) {
      return false;
    }

    final attempt = ++_attempt;
    final version = _tokens.beginLifecycle();

    _isLoading = true;
    _currentUser = null;
    _authenticatedVersion = null;
    _status = SessionStatus.signedOut;
    _errorMessage = null;

    notifyListeners();

    try {
      final user = await _authService.login(
        email: email,
        password: password,
        sessionVersion: version,
      );

      if (!_canUseResult(attempt, version)) {
        return false;
      }

      _currentUser = user;
      _authenticatedVersion = version;
      _status = SessionStatus.authenticated;

      return true;
    } on ObsoleteSessionOperation {
      return false;
    } on SessionStorageException catch (error) {
      if (_canUseResult(attempt, version)) {
        _errorMessage = error.userMessage;
      }

      return false;
    } on ApiException catch (error) {
      if (_canUseResult(attempt, version)) {
        _errorMessage = error.userMessage;
      }

      return false;
    } catch (_) {
      if (_canUseResult(attempt, version)) {
        _errorMessage = 'Something went wrong. Please try again.';
      }

      return false;
    } finally {
      _finishAttempt(attempt);
    }
  }

  Future<void> renewAuthenticatedSession({required int version}) {
    final user = _currentUser;

    if (_disposed ||
        !isAuthenticated ||
        user == null ||
        _authenticatedVersion != version ||
        !_tokens.isCurrent(version)) {
      return Future<void>.error(const ObsoleteSessionOperation());
    }

    final existing = _runtimeRenewalFuture;

    // Join before reading activeTokens: the coordinator temporarily
    // hides tokens while a replacement is being committed.
    if (existing != null &&
        _runtimeRenewalVersion == version &&
        _runtimeRenewalUserId == user.id) {
      return existing;
    }

    final attempt = _attempt;
    final userId = user.id;
    final refreshToken = _tokens.activeTokens?.refreshToken;

    late final Future<void> tracked;

    tracked =
        _performRuntimeRenewal(
          attempt: attempt,
          version: version,
          userId: userId,
          refreshToken: refreshToken,
        ).whenComplete(() {
          // An older completion must not clear a newer operation.
          if (identical(_runtimeRenewalFuture, tracked)) {
            _runtimeRenewalFuture = null;
            _runtimeRenewalVersion = null;
            _runtimeRenewalUserId = null;
          }
        });

    _runtimeRenewalVersion = version;
    _runtimeRenewalUserId = userId;
    _runtimeRenewalFuture = tracked;

    return tracked;
  }

  void _requireRuntimeOwner({
    required int attempt,
    required int version,
    required int userId,
  }) {
    if (!_canUseResult(attempt, version) ||
        !isAuthenticated ||
        _authenticatedVersion != version ||
        _currentUser?.id != userId) {
      throw const ObsoleteSessionOperation();
    }
  }

  Future<void> _performRuntimeRenewal({
    required int attempt,
    required int version,
    required int userId,
    required String? refreshToken,
  }) async {
    try {
      _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);

      // Never fall back to reading potentially suppressed or
      // partially written credentials from persistent storage.
      if (refreshToken == null || refreshToken.trim().isEmpty) {
        throw const SessionStorageException();
      }

      final renewedUser = await _authService.refreshAndValidateSession(
        version: version,
        refreshToken: refreshToken,
        expectedUserId: userId,
      );

      _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);

      // AuthService already checks this before commit.
      // Retain a controller boundary check as well.
      if (renewedUser.id != userId) {
        throw const SessionIdentityMismatchException();
      }

      if (_tokens.activeTokens == null) {
        throw const SessionStorageException();
      }

      _currentUser = renewedUser;
      _errorMessage = null;

      // Keep status, lifecycle, and authenticatedVersion unchanged.
      notifyListeners();

      // A listener could synchronously dispose this controller
      // or start another authentication operation.
      _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);
    } on ObsoleteSessionOperation {
      rethrow;
    } on SessionIdentityMismatchException {
      await _recoverRuntimeSession(
        attempt: attempt,
        version: version,
        userId: userId,
        clearCredentials: true,
        loginMessage:
            'The renewed session did not match your account. '
            'Please sign in again.',
      );

      rethrow;
    } on SessionStorageException {
      await _recoverRuntimeSession(
        attempt: attempt,
        version: version,
        userId: userId,
        clearCredentials: false,
      );

      rethrow;
    } on ApiException catch (error) {
      _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);

      if (error.statusCode == 401) {
        await _recoverRuntimeSession(
          attempt: attempt,
          version: version,
          userId: userId,
          clearCredentials: true,
          loginMessage:
              'Your session is no longer valid. Please sign in again.',
        );
      }

      // Network failures, timeouts, 429, 5xx, and other API failures
      // do not delete credentials or change authenticated state.
      rethrow;
    } catch (_) {
      _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);

      if (_tokens.activeTokens == null) {
        await _recoverRuntimeSession(
          attempt: attempt,
          version: version,
          userId: userId,
          clearCredentials: false,
        );

        throw const SessionStorageException();
      }

      throw const ApiException(
        'Session renewal could not be completed. Please try again.',
      );
    }
  }

  Future<void> _recoverRuntimeSession({
    required int attempt,
    required int version,
    required int userId,
    required bool clearCredentials,
    String loginMessage =
        'Your session is no longer valid. Please sign in again.',
  }) async {
    _requireRuntimeOwner(attempt: attempt, version: version, userId: userId);

    final recoveryAttempt = ++_attempt;

    // Revoke UI authentication before awaiting any storage work.
    // The existing checking screen has no recovery action buttons.
    _currentUser = null;
    _authenticatedVersion = null;
    _isLoading = true;
    _status = SessionStatus.checking;
    _errorMessage = null;

    final recoveryVersion = _tokens.beginLifecycle();

    notifyListeners();

    try {
      if (!_canUseResult(recoveryAttempt, recoveryVersion)) {
        throw const ObsoleteSessionOperation();
      }

      if (clearCredentials) {
        // This establishes suppression, attempts deletion, and
        // verifies that both credentials are absent.
        final cleared = await _tokens.clearCredentials(recoveryVersion);

        if (!_canUseResult(recoveryAttempt, recoveryVersion)) {
          throw const ObsoleteSessionOperation();
        }

        if (cleared) {
          _status = SessionStatus.signedOut;
          _errorMessage = loginMessage;
        } else {
          _status = SessionStatus.suppressed;
          _errorMessage =
              'Your session was rejected, but saved credentials remain '
              'on this device. Automatic sign-in is blocked.';
        }
      } else {
        // Commit/storage failure is not permission to delete
        // potentially recoverable credentials.
        await _tokens.suppressRestoration(recoveryVersion);

        if (!_canUseResult(recoveryAttempt, recoveryVersion)) {
          throw const ObsoleteSessionOperation();
        }

        _status = SessionStatus.storageFailure;
        _errorMessage =
            'Session credentials could not be accepted safely. '
            'Saved credentials have not been cleared. '
            'Automatic sign-in is blocked. Please retry or sign in again.';
      }
    } on ObsoleteSessionOperation {
      rethrow;
    } catch (_) {
      if (!_canUseResult(recoveryAttempt, recoveryVersion)) {
        throw const ObsoleteSessionOperation();
      }

      _status = SessionStatus.storageFailure;
      _errorMessage =
          'This device could not verify its saved sign-in state. '
          'Credentials may remain, and persistent suppression '
          'could not be confirmed. Please retry or sign in again.';
    } finally {
      // Existing ownership/disposal checks prevent this from
      // finishing a newer controller attempt.
      _finishAttempt(recoveryAttempt);
    }
  }

  void _finishAttempt(int attempt) {
    if (_disposed || attempt != _attempt) {
      return;
    }

    _isLoading = false;

    if (_status == SessionStatus.checking) {
      _status = SessionStatus.signedOut;
    }

    notifyListeners();
  }

  bool _ownsLogout(_LogoutOperation operation) {
    return identical(_logoutOperation, operation) &&
        _canUseResult(operation.attempt, operation.version);
  }

  Future<void> logout() {
    final existing = _logoutOperation;

    // Join before checking authentication: the first invocation has
    // already removed authenticated state.
    if (existing != null &&
        _ownsLogout(existing) &&
        !existing.completion.isCompleted) {
      return existing.completion.future;
    }

    final user = _currentUser;
    final version = _authenticatedVersion;
    final previousAttempt = _attempt;

    if (_disposed ||
        !isAuthenticated ||
        user == null ||
        version == null ||
        !_tokens.isCurrent(version)) {
      return Future<void>.error(const ObsoleteSessionOperation());
    }

    LogoutCredentialSnapshot? captured;
    var captureInternalFailure = false;

    try {
      captured = _tokens.captureCredentialsForLogout(
        version: version,
        expectedUserId: user.id,
      );
    } on ObsoleteSessionOperation {
      // Do not borrow credentials from another identity or lifecycle.
      // If this controller still owns its authenticated lifecycle,
      // local sign-out must nevertheless proceed.
    } on Exception {
      // Unavailable capture is not permission to read raw storage
      // or obtain credentials from a subsequently active session.
    } catch (_) {
      // Remember a programming failure without retaining its details.
      // Necessary local cleanup must still be attempted.
      captureInternalFailure = true;
    }

    // Capture itself is synchronous, but retain an explicit boundary
    // check before invalidating anything.
    if (!_canUseResult(previousAttempt, version) ||
        !isAuthenticated ||
        _authenticatedVersion != version ||
        _currentUser?.id != user.id) {
      return Future<void>.error(const ObsoleteSessionOperation());
    }

    final attempt = ++_attempt;

    // Calculate the expected lifecycle before beginLifecycle().
    // Its listeners run synchronously and could start another lifecycle.
    final logoutVersion = version + 1;

    final operation = _LogoutOperation(
      attempt: attempt,
      version: logoutVersion,
      remoteAttempted: captured != null,
      internalFailure: captureInternalFailure,
    );

    // Install single-flight ownership before any notification.
    _logoutOperation = operation;

    // Remove protected application state before lifecycle notification
    // and before the first await.
    _currentUser = null;
    _authenticatedVersion = null;
    _isLoading = true;
    _status = SessionStatus.checking;
    _errorMessage = null;

    _tokens.beginLifecycle();

    // This starts local suppression/cleanup immediately, and starts
    // remote logout independently using only the captured snapshot.
    unawaited(_runLogout(operation, credentials: captured, cleanupOnly: false));

    if (_ownsLogout(operation)) {
      notifyListeners();
    }

    return operation.completion.future;
  }

  Future<void> retryLogoutCleanup() {
    final previous = _logoutOperation;

    if (previous != null &&
        _ownsLogout(previous) &&
        !previous.completion.isCompleted) {
      return previous.completion.future;
    }

    if (previous == null ||
        !_ownsLogout(previous) ||
        previous.result == null ||
        previous.result!.localCleanupVerified) {
      return Future<void>.error(const ObsoleteSessionOperation());
    }

    final previousResult = previous.result!;

    final operation = _LogoutOperation(
      attempt: ++_attempt,
      version: previous.version,
      remoteAttempted: previousResult.remoteAttempted,
      remoteResult: previousResult.remoteResult,
    );

    _logoutOperation = operation;

    _currentUser = null;
    _authenticatedVersion = null;
    _isLoading = true;
    _status = SessionStatus.checking;
    _errorMessage = null;

    // Keep the existing revoked lifecycle. Do not recapture credentials,
    // create a new authenticated lifecycle, or resend remote logout.
    unawaited(_runLogout(operation, credentials: null, cleanupOnly: true));

    if (_ownsLogout(operation)) {
      notifyListeners();
    }

    return operation.completion.future;
  }

  Future<void> _runLogout(
    _LogoutOperation operation, {
    required LogoutCredentialSnapshot? credentials,
    required bool cleanupOnly,
  }) async {
    try {
      // Start local cleanup first. clearCredentials() establishes its
      // in-memory suppression synchronously and queues persistent work.
      final localWork = _performLogoutCleanup(operation);

      // The remote helper absorbs operational failures and programming
      // Errors into credential-free state, so neither can interrupt
      // local cleanup.
      final remoteWork = cleanupOnly
          ? Future<void>.value()
          : _performRemoteLogout(operation, credentials);

      // With eagerError false, completion waits for all work.
      // Both helpers also handle their own expected failure paths.
      await Future.wait<void>([localWork, remoteWork], eagerError: false);

      if (!_ownsLogout(operation)) {
        throw const ObsoleteSessionOperation();
      }

      if (operation.localOutcome == null) {
        // A current operation must not claim successful cleanup without
        // a verified local outcome.
        operation.localOutcome = LocalLogoutOutcome.storageFailure;
        operation.internalFailure = true;
      }

      _publishLogoutResult(operation);

      if (operation.internalFailure) {
        operation.completion.completeError(
          StateError(
            'An internal sign-out error occurred. '
            'Device cleanup was still attempted.',
          ),
          StackTrace.current,
        );
      } else {
        operation.completion.complete();
      }
    } on ObsoleteSessionOperation {
      operation.completion.completeError(
        const ObsoleteSessionOperation(),
        StackTrace.current,
      );
    } catch (_) {
      // Do not retain or expose raw errors, request information,
      // credentials, or backend messages.
      if (_ownsLogout(operation)) {
        operation.localOutcome ??= LocalLogoutOutcome.storageFailure;
        _publishLogoutResult(operation);
      }

      if (!operation.completion.isCompleted) {
        operation.completion.completeError(
          StateError(
            'An internal sign-out error occurred. '
            'Device cleanup was still attempted.',
          ),
          StackTrace.current,
        );
      }
    } finally {
      // An old logout must not stop a newer Login's loading indicator
      // or publish notifications into a newer/disposed controller state.
      if (_ownsLogout(operation)) {
        _finishAttempt(operation.attempt);
      }
    }
  }

  Future<void> _performLogoutCleanup(_LogoutOperation operation) async {
    try {
      // Storage ownership depends on lifecycle, not widget lifetime.
      // Disposing the controller must not cancel already-required
      // security cleanup for a still-current lifecycle.
      _tokens.requireCurrent(operation.version);

      final cleared = await _tokens.clearCredentials(operation.version);

      _tokens.requireCurrent(operation.version);

      operation.localOutcome = cleared
          ? LocalLogoutOutcome.cleared
          : LocalLogoutOutcome.credentialsRemain;
    } on ObsoleteSessionOperation {
      // The coordinator prevents obsolete cleanup from proceeding
      // against a newer session. Do not retry using the newer version.
    } on SessionStorageException {
      operation.localOutcome = LocalLogoutOutcome.storageFailure;
    } on Exception {
      operation.localOutcome = LocalLogoutOutcome.storageFailure;
    } catch (_) {
      operation.localOutcome = LocalLogoutOutcome.storageFailure;
      operation.internalFailure = true;
    }
  }

  Future<void> _performRemoteLogout(
    _LogoutOperation operation,
    LogoutCredentialSnapshot? credentials,
  ) async {
    if (credentials == null) {
      return;
    }

    try {
      operation.remoteResult = await _authService.logoutRemotely(credentials);
    } on Exception {
      // AuthService normally classifies operational failures itself.
      // Defensive fallback: no classified result means unconfirmed.
      operation.remoteResult = null;
    } catch (_) {
      // A programming Error must not prevent local cleanup.
      // Surface a sanitized failure only after both work items finish.
      operation.remoteResult = null;
      operation.internalFailure = true;
    }
  }

  void _publishLogoutResult(_LogoutOperation operation) {
    final result = SessionLogoutResult(
      localOutcome: operation.localOutcome!,
      remoteAttempted: operation.remoteAttempted,
      remoteResult: operation.remoteResult,
    );

    operation.result = result;

    switch (result.localOutcome) {
      case LocalLogoutOutcome.cleared:
        _status = SessionStatus.signedOut;

        if (result.remoteRevocationConfirmed) {
          _errorMessage =
              'You are signed out on this device. '
              'The server confirmed sign-out.';
        } else if (result.remoteResult?.outcome ==
            RemoteLogoutOutcome.rejected) {
          _errorMessage =
              'You are signed out on this device. '
              'The server rejected the sign-out request, '
              'so server-side sign-out was not confirmed.';
        } else {
          _errorMessage =
              'You are signed out on this device. '
              'We could not confirm server sign-out.';
        }

      case LocalLogoutOutcome.credentialsRemain:
        _status = SessionStatus.suppressed;
        _errorMessage =
            'Saved sign-in data remains on this device. '
            'Automatic sign-in is blocked. '
            'Retry device cleanup before treating sign-out as complete.';

      case LocalLogoutOutcome.storageFailure:
        _status = SessionStatus.storageFailure;
        _errorMessage =
            'Device sign-out could not be verified. '
            'Saved sign-in data may remain. '
            'Automatic sign-in is blocked in this running app, '
            'but protection after an app restart could not be verified. '
            'Retry device cleanup before closing the app.';
    }
  }

  void showLogin() {
    if (_disposed) {
      return;
    }

    final pendingLogout = _logoutOperation;

    // Do not bypass an incomplete or failed local logout cleanup.
    // A new Login is safe only after both saved credentials
    // have been verified absent.
    if (pendingLogout != null &&
        _ownsLogout(pendingLogout) &&
        pendingLogout.localOutcome != LocalLogoutOutcome.cleared) {
      return;
    }

    final leavingIncompleteLogout = isLoggingOut || canRetryLogoutCleanup;
    final wasSuppressed = _status == SessionStatus.suppressed;

    _attempt++;
    _tokens.beginLifecycle();

    _isLoading = false;
    _currentUser = null;
    _authenticatedVersion = null;
    _status = SessionStatus.signedOut;

    if (leavingIncompleteLogout) {
      _errorMessage =
          'Previous device sign-out may be incomplete. '
          'Automatic sign-in remains blocked in this app. '
          'Sign in intentionally to start a fresh session.';
    } else {
      _errorMessage = wasSuppressed
          ? 'Automatic sign-in remains blocked. '
                'Please sign in again.'
          : null;
    }

    notifyListeners();
  }

  void clearError() {
    if (_disposed || _errorMessage == null) {
      return;
    }

    _errorMessage = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _attempt++;

    _tokens.removeListener(_onLifecycleChanged);

    super.dispose();
  }
}
