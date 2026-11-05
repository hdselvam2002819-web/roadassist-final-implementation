import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/user_model.dart';
import '../services/api_exception.dart';
import '../services/auth_service.dart';
import '../services/profile_service.dart';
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

enum _ProfileImageStage { preparing, waitingForRenewal, serviceInvoked }

class _ProfileImageOperation {
  _ProfileImageOperation({
    required this.attempt,
    required this.version,
    required this.userId,
    required this.role,
  });

  final int attempt;
  final int version;
  final int userId;
  final String role;

  _ProfileImageStage stage = _ProfileImageStage.preparing;
}

/// Identifies one accepted Driver/Provider account-session scope.
///
/// Only SessionController can construct this type. Its ownership data is
/// private, and equality remains Object's identity-based equality.
///
/// This is an in-process ownership marker, not backend authorization.
final class ProfileAccountScope {
  ProfileAccountScope._({
    required this._attempt,
    required this._version,
    required this._userId,
    required this._role,
  });

  final int _attempt;
  final int _version;
  final int _userId;
  final String _role;

  @override
  String toString() => 'ProfileAccountScope';
}

class _ProfileReloadOperation {
  _ProfileReloadOperation(this.scope);

  final ProfileAccountScope scope;
  final Completer<bool> completion = Completer<bool>();

  // Reuse the ownership information already captured by the opaque scope.
  int get attempt => scope._attempt;
  int get version => scope._version;
  int get userId => scope._userId;
  String get role => scope._role;

  // Set immediately before invoking AuthService.getCurrentUser().
  // No access or refresh token is retained here.
  bool readInvoked = false;
  UserModel? userAtRead;
  int? imageGenerationAtRead;
  int? credentialRevisionAtRead;
}

class SessionController extends ChangeNotifier {
  SessionController(AuthService authService, {this._profileService})
    : _authService = authService,
      _tokens = authService.sessionTokens {
    _tokens.addListener(_onLifecycleChanged);
  }

  final AuthService _authService;
  final SessionTokenCoordinator _tokens;
  final ProfileService? _profileService;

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

  _ProfileImageOperation? _profileImageOperation;
  ApiException? _profileImageError;

  _ProfileReloadOperation? _profileReloadOperation;
  ApiException? _profileReloadError;

  // Image-publication ordering, not a credential revision.
  int _profileImageGeneration = 0;

  // Controller-lifetime presentation signal for accepted account/photo data.
  // Never reset during Logout, invalidation, or disposal.
  int _acceptedProfilePhotoRevision = 0;

  // Only the current accepted account-session scope is retained.
  ProfileAccountScope? _profileAccountScope;

  UserModel? get currentUser => _currentUser;
  SessionStatus get status => _status;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;

  /// Presentation invalidation signal for accepted account/photo data.
  ///
  /// This is not an authentication generation, credential revision,
  /// backend image version, or authorization check.
  int get acceptedProfilePhotoRevision => _acceptedProfilePhotoRevision;

  ApiException? get profileImageError => _profileImageError;

  ApiException? get profileReloadError => _profileReloadError;

  bool get isReloadingProfile {
    final operation = _profileReloadOperation;

    return operation != null && _ownsProfileReloadOperation(operation);
  }

  bool get canReloadProfile {
    return captureProfileAccountScope() != null &&
        _profileReloadOperation == null &&
        _profileImageOperation == null;
  }

  bool get isUpdatingProfileImage {
    final operation = _profileImageOperation;

    return operation != null && _ownsProfileImageOperation(operation);
  }

  bool get canMutateProfileImage {
    final user = _currentUser;

    return _profileService != null &&
        !_disposed &&
        !_isLoading &&
        !isLoggingOut &&
        !canRetryLogoutCleanup &&
        isAuthenticated &&
        user != null &&
        user.isEmailVerified &&
        (user.role == 'driver' || user.role == 'provider') &&
        _profileImageOperation == null;
  }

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

  /// Returns the already-issued scope, or null if it is not current.
  ///
  /// This method never creates scopes, changes state, performs I/O,
  /// accesses credentials, or notifies listeners.
  ProfileAccountScope? captureProfileAccountScope() {
    final scope = _profileAccountScope;

    return isProfileAccountScopeCurrent(scope) ? scope : null;
  }

  /// Checks ownership without changing controller or coordinator state.
  bool isProfileAccountScopeCurrent(ProfileAccountScope? scope) {
    if (scope == null ||
        !identical(scope, _profileAccountScope) ||
        !_canHaveProfileAccountScope) {
      return false;
    }

    final user = _currentUser!;

    return _canUseResult(scope._attempt, scope._version) &&
        _authenticatedVersion == scope._version &&
        user.id == scope._userId &&
        user.role == scope._role;
  }

  bool get _canHaveProfileAccountScope {
    final user = _currentUser;

    return !_disposed &&
        !_isLoading &&
        !isLoggingOut &&
        !canRetryLogoutCleanup &&
        isAuthenticated &&
        user != null &&
        user.isEmailVerified &&
        (user.role == 'driver' || user.role == 'provider');
  }

  void _revokeProfileAccountScope() {
    _profileAccountScope = null;
    _resetProfileReloadState();
  }

  void _resetProfileReloadState() {
    // Detach ownership immediately. Outstanding I/O may still finish,
    // but its worker cannot publish into this or a newer account.
    //
    // The worker settles its own completion Future when that work ends.
    _profileReloadOperation = null;
    _profileReloadError = null;
  }

  /// Called only at current, owned account-publication boundaries.
  ///
  /// Reuses an existing valid scope. Otherwise issues a fresh object for
  /// the eligible accepted identity, or leaves no scope.
  void _reconcileProfileAccountScope() {
    if (!_canHaveProfileAccountScope) {
      _revokeProfileAccountScope();
      return;
    }

    if (isProfileAccountScopeCurrent(_profileAccountScope)) {
      return;
    }

    final user = _currentUser!;

    _profileAccountScope = ProfileAccountScope._(
      attempt: _attempt,
      version: _authenticatedVersion!,
      userId: user.id,
      role: user.role,
    );
  }

  void _onLifecycleChanged() {
    if (_disposed) {
      return;
    }

    // Revoke even when Logout/recovery already cleared currentUser.
    _revokeProfileAccountScope();

    // Logout and runtime recovery may already have cleared currentUser.
    // Profile ownership must still be detached in those cases.
    _resetProfileImageState();

    if (_currentUser == null) {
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

    _revokeProfileAccountScope();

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

      if (result.status == SessionStatus.authenticated) {
        _acceptedProfilePhotoRevision++;
      }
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

    _revokeProfileAccountScope();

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
      _acceptedProfilePhotoRevision++;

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

  /// Returns true only when an image response was accepted and
  /// published for the still-current account.
  Future<bool> uploadProfileImage({
    required Uint8List bytes,
    required String fileName,
  }) {
    if (!canMutateProfileImage) {
      return Future<bool>.value(false);
    }

    // Snapshot permitted-size input across a possible renewal wait.
    // ProfileService rejects oversized input before API transport.
    final uploadBytes = bytes.length <= ProfileService.maxProfileImageBytes
        ? Uint8List.fromList(bytes)
        : bytes;

    return _runProfileImageMutation(
      (service) =>
          service.uploadProfileImage(bytes: uploadBytes, fileName: fileName),
    );
  }

  Future<bool> removeProfileImage() {
    return _runProfileImageMutation((service) => service.removeProfileImage());
  }

  /// Explicitly reloads the accepted Driver/Provider account.
  ///
  /// Returns true only when the response was published and that publication
  /// is still owned after notifying listeners.
  ///
  /// Concurrent calls using the same current scope share one operation.
  /// This method never automatically repeats the account read itself.
  Future<bool> reloadProfile({required ProfileAccountScope scope}) {
    if (!isProfileAccountScopeCurrent(scope)) {
      return Future<bool>.value(false);
    }

    final existing = _profileReloadOperation;

    if (existing != null) {
      if (identical(existing.scope, scope) &&
          _ownsProfileReloadOperation(existing)) {
        return existing.completion.future;
      }

      return Future<bool>.value(false);
    }

    if (!canReloadProfile) {
      return Future<bool>.value(false);
    }

    final operation = _ProfileReloadOperation(scope);

    // Install single-flight ownership before synchronous notifications.
    _profileReloadOperation = operation;
    _profileReloadError = null;

    unawaited(_performProfileReload(operation));

    return operation.completion.future;
  }

  bool _ownsProfileReloadOperation(_ProfileReloadOperation operation) {
    return identical(_profileReloadOperation, operation) &&
        isProfileAccountScopeCurrent(operation.scope);
  }

  void _requireProfileReloadOwner(_ProfileReloadOperation operation) {
    if (!_ownsProfileReloadOperation(operation)) {
      throw const ObsoleteSessionOperation();
    }
  }

  Future<void> _waitForProfileReloadRenewal(
    _ProfileReloadOperation operation,
  ) async {
    _requireProfileReloadOwner(operation);

    while (true) {
      final pending = _runtimeRenewalFuture;

      if (pending == null) {
        return;
      }

      if (_runtimeRenewalVersion != operation.version ||
          _runtimeRenewalUserId != operation.userId) {
        throw const ObsoleteSessionOperation();
      }

      // Renewal never waits for a profile reload.
      await pending;
      _requireProfileReloadOwner(operation);
    }
  }

  bool _profileReloadReadIsCurrent(_ProfileReloadOperation operation) {
    return _ownsProfileReloadOperation(operation) &&
        operation.readInvoked &&
        operation.userAtRead != null &&
        operation.credentialRevisionAtRead != null &&
        _runtimeRenewalFuture == null &&
        identical(_currentUser, operation.userAtRead) &&
        _profileImageOperation == null &&
        _profileImageGeneration == operation.imageGenerationAtRead &&
        _tokens.activeCredentialSnapshot?.revision ==
            operation.credentialRevisionAtRead &&
        _tokens.activeTokens?.validatedUserId == operation.userId;
  }

  ApiException _profileReloadSupersededError() {
    return const ApiException(
      'Your account or photo changed while refreshing. '
      'Your accepted profile was not replaced. '
      'Please refresh your profile again.',
    );
  }

  ApiException _profileReloadApiError(
    ApiException error, {
    required bool readInvoked,
  }) {
    if (!readInvoked) {
      return ApiException(
        'The profile refresh was not started. '
        'Please wait for your session check and try again.',
        statusCode: error.statusCode,
      );
    }

    final message = switch (error.statusCode) {
      200 =>
        'The server returned incomplete or invalid profile information. '
            'Your accepted profile has not been replaced. Please try again.',
      401 =>
        'The server did not authorize this profile refresh. '
            'Please try again.',
      403 => 'You do not have permission to refresh this profile.',
      429 =>
        'Too many requests. Please wait before refreshing your profile again.',
      _ =>
        'Your profile could not be refreshed right now. '
            'Your accepted profile has not been replaced. Please try again.',
    };

    // Preserve only useful status information, never backend messages,
    // field-error maps, request details, or raw exceptions.
    return ApiException(message, statusCode: error.statusCode);
  }

  Future<void> _handleProfileReloadFailure(
    _ProfileReloadOperation operation,
    Object error,
  ) async {
    if (!_ownsProfileReloadOperation(operation)) {
      return;
    }

    if (error is ObsoleteSessionOperation) {
      _profileReloadError = _profileReloadSupersededError();
      return;
    }

    // An in-progress renewal owns its own acceptance/recovery decisions.
    // Do not compete with it or attribute an old read failure to its
    // candidate/replacement credentials.
    if (_runtimeRenewalFuture != null) {
      _profileReloadError = _profileReloadSupersededError();
      return;
    }

    if (error is SessionStorageException || _tokens.activeTokens == null) {
      // A later accepted publication can make an earlier storage failure
      // obsolete. Do not suppress that newer accepted account.
      if (_tokens.activeTokens != null &&
          operation.readInvoked &&
          !_profileReloadReadIsCurrent(operation)) {
        _profileReloadError = _profileReloadSupersededError();
        return;
      }

      // Reuse existing guarded storage recovery. This suppresses unsafe
      // restoration but does not delete potentially recoverable tokens.
      await _recoverRuntimeSession(
        attempt: operation.attempt,
        version: operation.version,
        userId: operation.userId,
        clearCredentials: false,
      );

      return;
    }

    if (operation.readInvoked && !_profileReloadReadIsCurrent(operation)) {
      _profileReloadError = _profileReloadSupersededError();
      return;
    }

    if (error is SessionIdentityMismatchException && operation.readInvoked) {
      await _recoverRuntimeSession(
        attempt: operation.attempt,
        version: operation.version,
        userId: operation.userId,
        clearCredentials: true,
        loginMessage:
            'The account response did not match your signed-in account. '
            'Please sign in again.',
      );

      return;
    }

    if (error is ApiException) {
      if (operation.readInvoked && error.statusCode == 401) {
        // Reaching this branch means the operation still owns its scope,
        // no renewal is pending, and the accepted publication/credential
        // fences have not changed since the account read began.
        await _recoverRuntimeSession(
          attempt: operation.attempt,
          version: operation.version,
          userId: operation.userId,
          clearCredentials: true,
          loginMessage:
              'Your session is no longer valid. Please sign in again.',
        );

        return;
      }

      _profileReloadError = _profileReloadApiError(
        error,
        readInvoked: operation.readInvoked,
      );

      return;
    }

    _profileReloadError = const ApiException(
      'Your profile could not be refreshed safely. Please try again.',
    );
  }

  Future<void> _performProfileReload(_ProfileReloadOperation operation) async {
    try {
      notifyListeners();

      // A listener may synchronously begin Logout, Login, or disposal.
      _requireProfileReloadOwner(operation);

      await _waitForProfileReloadRenewal(operation);
      _requireProfileReloadOwner(operation);

      // Another renewal could start between the awaited helper's
      // completion and this continuation. Do not dispatch in that gap.
      if (_runtimeRenewalFuture != null) {
        _profileReloadError = _profileReloadSupersededError();
        return;
      }

      if (_profileImageOperation != null) {
        _profileReloadError = const ApiException(
          'A photo action is still in progress. '
          'Please wait before refreshing your profile.',
        );

        return;
      }

      final credentialRevision = _tokens.activeCredentialSnapshot?.revision;

      if (credentialRevision == null ||
          _tokens.activeTokens?.validatedUserId != operation.userId) {
        throw const SessionStorageException();
      }

      // Capture fences immediately before service invocation.
      // No await or notification occurs between these assignments
      // and the getCurrentUser() call.
      operation.userAtRead = _currentUser!;
      operation.imageGenerationAtRead = _profileImageGeneration;
      operation.credentialRevisionAtRead = credentialRevision;
      operation.readInvoked = true;

      final updatedUser = await _authService.getCurrentUser();

      _requireProfileReloadOwner(operation);

      // A concurrent renewal might still be committing/publishing.
      // Join it; never start another renewal from this controller method.
      await _waitForProfileReloadRenewal(operation);
      _requireProfileReloadOwner(operation);

      if (!_profileReloadReadIsCurrent(operation)) {
        _profileReloadError = _profileReloadSupersededError();
        return;
      }

      // AuthService already validates these values. Retain a small
      // defensive controller boundary for substituted service results.
      if (updatedUser.id <= 0 ||
          !const {'driver', 'provider', 'admin'}.contains(updatedUser.role)) {
        throw const ApiException(
          'The account response was invalid.',
          statusCode: 200,
        );
      }

      if (updatedUser.id != operation.userId) {
        throw const SessionIdentityMismatchException();
      }

      if (!updatedUser.isEmailVerified) {
        // HTTP 200 remains HTTP 200. This is an explicit account-policy
        // recovery decision, not a fabricated authentication response.
        await _recoverRuntimeSession(
          attempt: operation.attempt,
          version: operation.version,
          userId: operation.userId,
          clearCredentials: true,
          loginMessage:
              'Your account requires email verification. '
              'Please verify your email before signing in again.',
        );

        return;
      }

      _publishProfileReload(operation, updatedUser);
    } catch (error) {
      try {
        await _handleProfileReloadFailure(operation, error);
      } on ObsoleteSessionOperation {
        // A newer lifecycle or recovery operation owns the session.
      } catch (_) {
        if (_ownsProfileReloadOperation(operation)) {
          _profileReloadError = const ApiException(
            'Your profile could not be refreshed safely. Please try again.',
          );
        }
      }
    } finally {
      try {
        if (_ownsProfileReloadOperation(operation)) {
          // Complete visible busy/error state before notification.
          // A reentrant listener may start a new operation afterward.
          _profileReloadOperation = null;
          notifyListeners();
        }
      } finally {
        if (!operation.completion.isCompleted) {
          operation.completion.complete(false);
        }
      }
    }
  }

  void _publishProfileReload(
    _ProfileReloadOperation operation,
    UserModel updatedUser,
  ) {
    _requireProfileReloadOwner(operation);

    if (!_profileReloadReadIsCurrent(operation)) {
      throw const ObsoleteSessionOperation();
    }

    final roleChanged = operation.role != updatedUser.role;

    // Detach this operation before deliberately revoking its old scope.
    // Its own accepted role transition must not cancel its publication.
    _profileReloadOperation = null;
    _profileReloadError = null;

    if (roleChanged) {
      _revokeProfileAccountScope();
      _resetProfileImageState();
    } else {
      _profileImageError = null;
      _profileImageGeneration++;
    }

    _currentUser = updatedUser;
    _acceptedProfilePhotoRevision++;

    // Same-role publication retains a valid scope. Role changes issue a
    // fresh eligible scope, or no Profile scope for Administrator.
    _reconcileProfileAccountScope();

    // Account, image revision, scope and terminal reload state are now
    // coherent. Do not add a separate revision notification.
    notifyListeners();

    // Do not require the intentionally revoked old role scope here.
    // Instead verify ownership of the actual accepted publication.
    final stillOwned =
        _canUseResult(operation.attempt, operation.version) &&
        !_isLoading &&
        !isLoggingOut &&
        !canRetryLogoutCleanup &&
        isAuthenticated &&
        _authenticatedVersion == operation.version &&
        identical(_currentUser, updatedUser);

    if (!operation.completion.isCompleted) {
      operation.completion.complete(stillOwned);
    }
  }

  bool _canUseProfileImageAccount(_ProfileImageOperation operation) {
    final user = _currentUser;

    return _canUseResult(operation.attempt, operation.version) &&
        !_isLoading &&
        !isLoggingOut &&
        !canRetryLogoutCleanup &&
        isAuthenticated &&
        _authenticatedVersion == operation.version &&
        user != null &&
        user.id == operation.userId &&
        user.role == operation.role &&
        user.isEmailVerified &&
        (user.role == 'driver' || user.role == 'provider');
  }

  bool _ownsProfileImageOperation(_ProfileImageOperation operation) {
    return identical(_profileImageOperation, operation) &&
        _canUseProfileImageAccount(operation);
  }

  void _requireProfileImageOwner(_ProfileImageOperation operation) {
    if (!_ownsProfileImageOperation(operation)) {
      throw const ObsoleteSessionOperation();
    }
  }

  void _resetProfileImageState() {
    _profileImageOperation = null;
    _profileImageError = null;
    _profileImageGeneration++;
  }

  UserModel _withProfileImage(UserModel user, String? image) {
    return UserModel(
      id: user.id,
      username: user.username,
      email: user.email,
      role: user.role,
      phoneNumber: user.phoneNumber,
      isEmailVerified: user.isEmailVerified,
      profileImage: image,
    );
  }

  Future<void> _waitForProfileImageDispatch(
    _ProfileImageOperation operation,
  ) async {
    _requireProfileImageOwner(operation);

    // Covers controller renewal already running before this action.
    // Renewal never waits for the profile operation.
    while (true) {
      final pending = _runtimeRenewalFuture;

      if (pending == null) {
        break;
      }

      if (_runtimeRenewalVersion != operation.version ||
          _runtimeRenewalUserId != operation.userId) {
        throw const ObsoleteSessionOperation();
      }

      operation.stage = _ProfileImageStage.waitingForRenewal;

      await pending;
      _requireProfileImageOwner(operation);

      operation.stage = _ProfileImageStage.preparing;
    }

    _requireProfileImageOwner(operation);

    // Never read raw storage or borrow staged/unaccepted credentials.
    final accepted = _tokens.activeTokens;

    if (accepted == null || accepted.validatedUserId != operation.userId) {
      throw const SessionStorageException();
    }
  }

  ApiException _profileImageNotStartedError(
    _ProfileImageStage stage, {
    int? statusCode,
  }) {
    final message = stage == _ProfileImageStage.waitingForRenewal
        ? 'Session renewal could not be completed. '
              'The profile image action was not started.'
        : 'The profile image action was not started. '
              'Please check your session and try again.';

    return ApiException(message, statusCode: statusCode);
  }

  ApiException _profileImageUnconfirmedError({int? statusCode}) {
    return ApiException(
      'The profile image change could not be confirmed. '
      'It may already have been saved. '
      'Please refresh your profile before trying again.',
      statusCode: statusCode,
    );
  }

  ApiException _profileImageApiError(
    ApiException error, {
    required _ProfileImageStage stage,
  }) {
    // An error from preparation or existing renewal is not an
    // uncertain result of an image mutation that was never started.
    if (stage != _ProfileImageStage.serviceInvoked) {
      return _profileImageNotStartedError(stage, statusCode: error.statusCode);
    }

    // ProfileService performs these checks before calling ApiClient.
    // HTTP 400 also preserves the backend's validation feedback.
    if (error.statusCode == 400 ||
        (error.statusCode == null &&
            error.fieldErrors.containsKey('profile_image'))) {
      return error;
    }

    if (error.statusCode == 401) {
      return const ApiException(
        'The server did not authorize this profile image action. '
        'It was not automatically retried.',
        statusCode: 401,
      );
    }

    if (error.statusCode == 403) {
      return const ApiException(
        'You do not have permission to change this profile image.',
        statusCode: 403,
      );
    }

    if (error.statusCode == 429) {
      return const ApiException(
        'Too many requests. Please wait before trying again.',
        statusCode: 429,
      );
    }

    // Service invocation is not proof of network dispatch. For these
    // failures the existing interface cannot confirm the server outcome.
    return _profileImageUnconfirmedError(statusCode: error.statusCode);
  }

  Future<bool> _runProfileImageMutation(
    Future<UserModel> Function(ProfileService service) mutate,
  ) async {
    if (!canMutateProfileImage) {
      return false;
    }

    final service = _profileService!;
    final user = _currentUser!;

    final operation = _ProfileImageOperation(
      attempt: _attempt,
      version: _authenticatedVersion!,
      userId: user.id,
      role: user.role,
    );

    // Install ownership before notifying synchronous listeners.
    _profileImageOperation = operation;
    _profileImageError = null;
    _profileImageGeneration++;

    var published = false;

    try {
      notifyListeners();

      // A listener could synchronously begin Logout or dispose us.
      _requireProfileImageOwner(operation);

      await _waitForProfileImageDispatch(operation);
      _requireProfileImageOwner(operation);

      // This marks service invocation, not proven network dispatch.
      operation.stage = _ProfileImageStage.serviceInvoked;
      final updatedUser = await mutate(service);

      _requireProfileImageOwner(operation);

      if (updatedUser.id != operation.userId ||
          updatedUser.role != operation.role ||
          !updatedUser.isEmailVerified) {
        _profileImageError = const ApiException(
          'The profile image response did not match your accepted account. '
          'The change could not be confirmed.',
        );

        return false;
      }

      // Preserve newer accepted non-image data from runtime renewal.
      final latestUser = _currentUser!;

      _currentUser = _withProfileImage(latestUser, updatedUser.profileImage);
      _acceptedProfilePhotoRevision++;

      published = true;
    } on ObsoleteSessionOperation {
      // Do not publish errors or change a newer operation's state.
    } on SessionStorageException catch (error) {
      if (_ownsProfileImageOperation(operation)) {
        _profileImageError =
            operation.stage == _ProfileImageStage.serviceInvoked
            ? _profileImageUnconfirmedError()
            : ApiException(
                'The profile image action was not started. '
                '${error.userMessage}',
              );
      }
    } on ApiException catch (error) {
      if (_ownsProfileImageOperation(operation)) {
        _profileImageError = _profileImageApiError(
          error,
          stage: operation.stage,
        );
      }
    } catch (_) {
      if (_ownsProfileImageOperation(operation)) {
        // Never retain or display raw operational/programming errors.
        _profileImageError =
            operation.stage == _ProfileImageStage.serviceInvoked
            ? _profileImageUnconfirmedError()
            : _profileImageNotStartedError(operation.stage);
      }
    } finally {
      if (_ownsProfileImageOperation(operation)) {
        _profileImageOperation = null;

        // Settle the ordering boundary on success and failure,
        // including uncertain outcomes.
        _profileImageGeneration++;

        notifyListeners();
      }
    }

    // Completion notification can synchronously initiate Logout.
    return published && _canUseProfileImageAccount(operation);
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
    final imageGenerationAtStart = _profileImageGeneration;
    final imageMutationAtStart = _profileImageOperation != null;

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

      final latestUser = _currentUser!;

      if (latestUser.role != renewedUser.role) {
        // A role reversal must never revive the previous scope.
        _revokeProfileAccountScope();

        // The newly validated role and account data are authoritative.
        // Detach mutations belonging to the previous role, and do not
        // carry an image from that invalidated operation into this role.
        _resetProfileImageState();
        _currentUser = renewedUser;
      } else {
        final preserveCurrentImage =
            imageMutationAtStart ||
            imageGenerationAtStart != _profileImageGeneration ||
            _profileImageOperation != null;

        _currentUser = preserveCurrentImage
            ? _withProfileImage(renewedUser, latestUser.profileImage)
            : renewedUser;
      }

      final publishedUser = _currentUser!;

      if (latestUser.role != publishedUser.role ||
          latestUser.profileImage != publishedUser.profileImage) {
        _acceptedProfilePhotoRevision++;
      }

      // Preserve a valid same-role scope, issue one for an eligible new
      // role, or retain no scope for an ineligible account.
      _reconcileProfileAccountScope();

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

    _revokeProfileAccountScope();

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

    // Login/restoration scope becomes visible with the existing final
    // notification, never while identity validation is still loading.
    _reconcileProfileAccountScope();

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

    _revokeProfileAccountScope();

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

    _revokeProfileAccountScope();

    final operation = _LogoutOperation(
      attempt: ++_attempt,
      version: previous.version,
      remoteAttempted: previousResult.remoteAttempted,
      remoteResult: previousResult.remoteResult,
    );

    _logoutOperation = operation;

    // Cleanup retry retains its revoked lifecycle, so there is
    // no coordinator lifecycle notification to reset profile state.
    _resetProfileImageState();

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

    _revokeProfileAccountScope();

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
    _revokeProfileAccountScope();

    _disposed = true;
    _attempt++;
    _resetProfileImageState();

    _tokens.removeListener(_onLifecycleChanged);

    super.dispose();
  }
}
