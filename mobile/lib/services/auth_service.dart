import '../config/api_config.dart';
import '../models/user_model.dart';
import 'api_client.dart';
import 'api_exception.dart';
import 'session_token_coordinator.dart';
import 'token_storage_service.dart';

class SessionIdentityMismatchException implements Exception {
  const SessionIdentityMismatchException();

  @override
  String toString() =>
      'The renewed session does not match the signed-in account.';
}

/// The editable account details returned by /api/auth/account-details/.
/// Email, role and verification status remain outside ordinary editing.
class EditableAccountDetails {
  const EditableAccountDetails({
    required this.username,
    required this.phoneNumber,
  });

  final String username;
  final String phoneNumber;

  factory EditableAccountDetails.fromData(dynamic data) {
    if (data is! Map ||
        data['username'] is! String ||
        data['phone_number'] is! String ||
        (data['username'] as String).trim().isEmpty ||
        (data['phone_number'] as String).trim().isEmpty) {
      throw const ApiException(
        'The server returned incomplete account details. Please try again.',
      );
    }

    return EditableAccountDetails(
      username: data['username'] as String,
      phoneNumber: data['phone_number'] as String,
    );
  }
}

class PasswordResetResult {
  const PasswordResetResult({
    required this.message,
    required this.localTokensCleared,
  });

  final String message;
  final bool localTokensCleared;
}

enum RemoteLogoutOutcome { confirmed, rejected, uncertain }

class RemoteLogoutResult {
  const RemoteLogoutResult._({required this.outcome, this.statusCode});

  final RemoteLogoutOutcome outcome;
  final int? statusCode;

  bool get isConfirmed => outcome == RemoteLogoutOutcome.confirmed;

  @override
  String toString() =>
      'RemoteLogoutResult('
      'outcome: ${outcome.name}, '
      'statusCode: $statusCode)';
}

enum SessionStatus {
  signedOut,
  checking,
  authenticated,
  temporaryFailure,
  storageFailure,
  suppressed,
}

class SessionRestorationResult {
  const SessionRestorationResult(this.status, {this.user, this.message});

  final SessionStatus status;
  final UserModel? user;
  final String? message;
}

class AuthService {
  AuthService(this._apiClient, TokenStorageService tokenStorage) {
    if (!identical(tokenStorage, sessionTokens.storage)) {
      throw ArgumentError(
        'AuthService and ApiClient must share token storage.',
      );
    }
  }

  final ApiClient _apiClient;

  // Authenticated endpoints. None of these mutations may be auto-retried.
  static const _accountDetailsEndpoint = '/api/auth/account-details/';
  static const _emailChangeRequestEndpoint = '/api/auth/email-change/request/';
  static const _emailChangeConfirmEndpoint = '/api/auth/email-change/confirm/';

  /// Read the authoritative username and phone number.
  Future<EditableAccountDetails> getEditableAccountDetails() async {
    // /me/ is already eligible for guarded read-only token renewal.
    await getCurrentUser();
    final response = await _apiClient.get(_accountDetailsEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Account details could not be loaded.');
    }
    return EditableAccountDetails.fromData(response.data);
  }

  /// A one-shot PATCH; a failed or uncertain response is not retried here.
  Future<EditableAccountDetails> updateEditableAccountDetails({
    required String username,
    required String phoneNumber,
  }) async {
    final response = await _apiClient.patch(
      _accountDetailsEndpoint,
      data: {'username': username.trim(), 'phone_number': phoneNumber.trim()},
    );
    if (response.statusCode != 200 ||
        response.data is! Map ||
        (response.data as Map)['details'] is! Map) {
      throw const ApiException(
        'The account update could not be confirmed. Check saved details.',
      );
    }
    return EditableAccountDetails.fromData((response.data as Map)['details']);
  }

  /// For already-verified accounts only; the server rechecks the password.
  Future<String> requestVerifiedEmailChange({
    required String newEmail,
    required String currentPassword,
  }) async {
    final response = await _apiClient.post(
      _emailChangeRequestEndpoint,
      data: {'new_email': newEmail.trim(), 'current_password': currentPassword},
    );
    if (response.statusCode != 200) {
      throw const ApiException('The verification request was not confirmed.');
    }
    return _messageFromResponse(response.data);
  }

  /// A successful confirmation changes the account email at the server.
  /// The caller must then use SessionController.logout() and reauthenticate.
  Future<String> confirmVerifiedEmailChange({required String code}) async {
    final response = await _apiClient.post(
      _emailChangeConfirmEndpoint,
      data: {'code': code.trim()},
    );
    if (response.statusCode != 200 ||
        response.data is! Map ||
        (response.data as Map)['sign_in_again'] != true) {
      throw const ApiException(
        'The email change could not be confirmed. Check your account before retrying.',
      );
    }
    return _messageFromResponse(response.data);
  }

  SessionTokenCoordinator get sessionTokens => _apiClient.sessionTokens;

  Future<UserModel>? _refreshFuture;
  int? _refreshVersion;
  int? _refreshExpectedUserId;
  String? _refreshTokenInFlight;
  int? _pendingResetCleanupVersion;

  Future<UserModel> login({
    required String email,
    required String password,
    int? sessionVersion,
  }) async {
    final version = sessionVersion ?? sessionTokens.beginLifecycle();

    sessionTokens.requireCurrent(version);

    await sessionTokens.suppressRestoration(version);
    sessionTokens.requireCurrent(version);

    final response = await _apiClient.post(
      ApiConfig.loginEndpoint,
      data: {'email': email.trim(), 'password': password},
    );

    sessionTokens.requireCurrent(version);

    final data = _responseMap(response.data);
    final accessToken = data['access'];
    final refreshToken = data['refresh'];
    final loginUser = data['user'];

    if (accessToken is! String ||
        accessToken.trim().isEmpty ||
        refreshToken is! String ||
        refreshToken.trim().isEmpty ||
        loginUser is! Map ||
        loginUser['id'] is! int) {
      throw const ApiException(
        'The login response was incomplete. Please try again.',
      );
    }

    final user = await _validateIdentity(version, accessToken);

    if (user.id != loginUser['id']) {
      throw const ApiException(
        'The server returned inconsistent sign-in information.',
      );
    }

    await sessionTokens.commitValidatedSession(
      version,
      SessionTokenPair(
        accessToken: accessToken,
        refreshToken: refreshToken,
        validatedUserId: user.id,
      ),
    );

    sessionTokens.requireCurrent(version);
    _pendingResetCleanupVersion = null;

    return user;
  }

  Future<RemoteLogoutResult> logoutRemotely(
    LogoutCredentialSnapshot credentials,
  ) async {
    try {
      // Exactly one transport invocation. The caller captured these
      // credentials before invalidating the session being closed.
      final response = await _apiClient.logoutWithCapturedCredentials(
        credentials,
      );

      if (response.statusCode == 200) {
        // Do not parse or forward the response body or display message.
        return const RemoteLogoutResult._(
          outcome: RemoteLogoutOutcome.confirmed,
          statusCode: 200,
        );
      }

      // Defensive handling for test fakes or a future transport change.
      return _unconfirmedRemoteLogoutResult(response.statusCode);
    } on ApiException catch (error) {
      // Keep only the HTTP status. Never forward backend messages,
      // field errors, or credential-bearing diagnostic information.
      return _unconfirmedRemoteLogoutResult(error.statusCode);
    } on Exception {
      // An unexpected operational exception provides no reliable
      // confirmation or HTTP status. Do not stringify or retain it.
      return const RemoteLogoutResult._(outcome: RemoteLogoutOutcome.uncertain);
    }
  }

  RemoteLogoutResult _unconfirmedRemoteLogoutResult(int? statusCode) {
    // HTTP 408 is treated conservatively as a timeout/uncertain outcome.
    // Other 4xx responses represent rejection of this request, not
    // proof that the refresh token remains valid.
    final isHttpRejection =
        statusCode != null &&
        statusCode >= 400 &&
        statusCode < 500 &&
        statusCode != 408;

    return RemoteLogoutResult._(
      outcome: isHttpRejection
          ? RemoteLogoutOutcome.rejected
          : RemoteLogoutOutcome.uncertain,
      statusCode: statusCode,
    );
  }

  Future<UserModel> register({
    required String username,
    required String email,
    required String phoneNumber,
    required String role,
    required String password,
    required String passwordConfirm,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.registerEndpoint,
      data: {
        'username': username.trim(),
        'email': email.trim(),
        'phone_number': phoneNumber.trim(),
        'role': role,
        'password': password,
        'password_confirm': passwordConfirm,
      },
    );

    final data = _responseMap(response.data);
    final userData = data['user'];

    if (userData is! Map) {
      throw const ApiException(
        'The registration response was incomplete. Please try again.',
      );
    }

    return UserModel.fromJson(Map<String, dynamic>.from(userData));
  }

  Future<UserModel> getCurrentUser() async {
    // Keep ordinary authenticated GET behavior, including ApiClient's
    // existing bounded renewal/replay policy for this endpoint.
    final response = await _apiClient.get(ApiConfig.meEndpoint);
    final statusCode = response.statusCode;

    if (statusCode != 200) {
      throw ApiException(
        'The server did not confirm the account information. '
        'Please try again.',
        statusCode: statusCode,
      );
    }

    const invalidResponseMessage =
        'The server returned incomplete or invalid account information. '
        'Please try again.';

    final data = response.data;

    if (data is! Map || data.keys.any((key) => key is! String)) {
      throw ApiException(invalidResponseMessage, statusCode: statusCode);
    }

    final id = data['id'];
    final username = data['username'];
    final email = data['email'];
    final role = data['role'];
    final phoneNumber = data['phone_number'];
    final isEmailVerified = data['is_email_verified'];
    final profileImage = data['profile_image'];

    if (id is! int ||
        id <= 0 ||
        username is! String ||
        email is! String ||
        role is! String ||
        !const {'driver', 'provider', 'admin'}.contains(role) ||
        phoneNumber is! String ||
        isEmailVerified is! bool ||
        !data.containsKey('profile_image') ||
        (profileImage != null &&
            (profileImage is! String || profileImage.trim().isEmpty))) {
      throw ApiException(invalidResponseMessage, statusCode: statusCode);
    }

    // Construct only the validated account fields. Extra response fields
    // and backend diagnostic text are not retained in UserModel.
    //
    // A false verification flag remains account data, not a fabricated
    // HTTP rejection. SessionController owns publication/eligibility.
    //
    // Image strings remain untrusted URL metadata. The existing
    // ProfileService URL resolver must authorize any later image fetch.
    return UserModel(
      id: id,
      username: username,
      email: email,
      role: role,
      phoneNumber: phoneNumber,
      isEmailVerified: isEmailVerified,
      profileImage: profileImage,
    );
  }

  Future<UserModel> _validateIdentity(int version, String accessToken) async {
    sessionTokens.requireCurrent(version);

    final response = await _apiClient.getWithAccessToken(
      ApiConfig.meEndpoint,
      accessToken: accessToken,
    );

    sessionTokens.requireCurrent(version);

    if (response.statusCode != 200) {
      throw ApiException(
        'The server did not confirm the saved session.',
        statusCode: response.statusCode,
      );
    }

    final user = UserModel.fromJson(_responseMap(response.data));

    if (!user.isEmailVerified) {
      throw const ApiException(
        'Please verify your email before signing in.',
        statusCode: 401,
      );
    }

    return user;
  }

  Future<SessionRestorationResult> restoreSession({
    required int version,
  }) async {
    try {
      final saved = await sessionTokens.readSavedSession(version);
      sessionTokens.requireCurrent(version);

      if (saved.restorationSuppressed) {
        return const SessionRestorationResult(
          SessionStatus.suppressed,
          message:
              'Automatic sign-in is disabled on this device. '
              'Previous sign-in data may still be stored. '
              'Sign in again intentionally to create a fresh session.',
        );
      }

      final accessToken = saved.accessToken;
      final refreshToken = saved.refreshToken;

      if (accessToken == null && refreshToken == null) {
        return const SessionRestorationResult(SessionStatus.signedOut);
      }

      if (refreshToken == null) {
        return const SessionRestorationResult(
          SessionStatus.storageFailure,
          message:
              'Saved sign-in data is incomplete. '
              'It has not been used or deleted. Please sign in again.',
        );
      }

      if (accessToken != null) {
        try {
          final user = await _validateIdentity(version, accessToken);

          await sessionTokens.acceptSavedSession(
            version,
            SessionTokenPair(
              accessToken: accessToken,
              refreshToken: refreshToken,
              validatedUserId: user.id,
            ),
          );

          sessionTokens.requireCurrent(version);

          return SessionRestorationResult(
            SessionStatus.authenticated,
            user: user,
          );
        } on ApiException catch (error) {
          if (error.statusCode != 401) {
            rethrow;
          }

          // A rejected access token may be renewable.
        }
      }

      final user = await refreshAndValidateSession(
        version: version,
        refreshToken: refreshToken,
      );

      sessionTokens.requireCurrent(version);

      return SessionRestorationResult(SessionStatus.authenticated, user: user);
    } on ObsoleteSessionOperation {
      rethrow;
    } on SessionStorageException catch (error) {
      return SessionRestorationResult(
        SessionStatus.storageFailure,
        message: error.userMessage,
      );
    } on ApiException catch (error) {
      sessionTokens.requireCurrent(version);

      if (error.statusCode == 401) {
        return _rejectSavedSession(version);
      }

      return const SessionRestorationResult(
        SessionStatus.temporaryFailure,
        message:
            'The saved session could not be checked right now. '
            'Saved credentials have not been deleted. Please retry.',
      );
    } catch (_) {
      sessionTokens.requireCurrent(version);

      return const SessionRestorationResult(
        SessionStatus.temporaryFailure,
        message:
            'The session check could not be completed safely. '
            'Saved credentials have not been deleted. Please retry.',
      );
    }
  }

  Future<SessionRestorationResult> _rejectSavedSession(int version) async {
    try {
      final cleared = await sessionTokens.clearCredentials(version);
      sessionTokens.requireCurrent(version);

      if (!cleared) {
        return const SessionRestorationResult(
          SessionStatus.suppressed,
          message:
              'The saved session was rejected, but credentials remain '
              'on this device. Automatic sign-in is blocked.',
        );
      }

      return const SessionRestorationResult(
        SessionStatus.signedOut,
        message: 'Your saved session is no longer valid. Please sign in.',
      );
    } on ObsoleteSessionOperation {
      rethrow;
    } on SessionStorageException {
      sessionTokens.requireCurrent(version);

      return const SessionRestorationResult(
        SessionStatus.storageFailure,
        message:
            'Device cleanup could not be verified. Saved credentials '
            'may remain. Please retry or sign in intentionally.',
      );
    }
  }

  Future<UserModel> refreshAndValidateSession({
    required int version,
    required String refreshToken,
    int? expectedUserId,
  }) {
    sessionTokens.requireCurrent(version);

    final existing = _refreshFuture;

    if (existing != null && _refreshVersion == version) {
      // Callers may share a refresh only when they agree
      // on the session identity and refresh credential.
      if (_refreshExpectedUserId != expectedUserId ||
          _refreshTokenInFlight != refreshToken) {
        return Future<UserModel>.error(const ObsoleteSessionOperation());
      }

      return existing;
    }

    late final Future<UserModel> tracked;

    tracked =
        _performRefreshAndValidation(
          version: version,
          refreshToken: refreshToken,
          expectedUserId: expectedUserId,
        ).whenComplete(() {
          if (identical(_refreshFuture, tracked)) {
            _refreshFuture = null;
            _refreshVersion = null;
            _refreshExpectedUserId = null;
            _refreshTokenInFlight = null;
          }
        });

    _refreshVersion = version;
    _refreshExpectedUserId = expectedUserId;
    _refreshTokenInFlight = refreshToken;
    _refreshFuture = tracked;

    return tracked;
  }

  Future<UserModel> _performRefreshAndValidation({
    required int version,
    required String refreshToken,
    int? expectedUserId,
  }) async {
    sessionTokens.requireCurrent(version);

    final response = await _apiClient.post(
      ApiConfig.tokenRefreshEndpoint,
      data: {'refresh': refreshToken},
    );

    sessionTokens.requireCurrent(version);

    if (response.statusCode != 200) {
      throw ApiException(
        'The server did not confirm the session renewal.',
        statusCode: response.statusCode,
      );
    }

    final data = _responseMap(response.data);
    final accessToken = data['access'];
    final replacementRefreshToken = data['refresh'];

    if (accessToken is! String ||
        accessToken.trim().isEmpty ||
        (replacementRefreshToken != null &&
            (replacementRefreshToken is! String ||
                replacementRefreshToken.trim().isEmpty))) {
      throw const ApiException(
        'The server returned an incomplete session renewal.',
      );
    }

    final user = await _validateIdentity(version, accessToken);

    // An active session must never silently switch accounts.
    if (expectedUserId != null && user.id != expectedUserId) {
      throw const SessionIdentityMismatchException();
    }

    await sessionTokens.commitValidatedSession(
      version,
      SessionTokenPair(
        accessToken: accessToken,
        refreshToken: replacementRefreshToken is String
            ? replacementRefreshToken
            : refreshToken,
        validatedUserId: user.id,
      ),
    );

    sessionTokens.requireCurrent(version);

    return user;
  }

  Future<String> verifyEmail({
    required String uid,
    required String token,
  }) async {
    final response = await _apiClient.post(
      ApiConfig.verifyEmailEndpoint,
      data: {'uid': uid.trim(), 'token': token.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<String> resendVerification({required String email}) async {
    final response = await _apiClient.post(
      ApiConfig.resendVerificationEndpoint,
      data: {'email': email.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<String> requestPasswordReset({required String email}) async {
    final response = await _apiClient.post(
      ApiConfig.passwordResetRequestEndpoint,
      data: {'email': email.trim()},
    );

    return _messageFromResponse(response.data);
  }

  Future<PasswordResetResult> confirmPasswordReset({
    required String uid,
    required String token,
    required String newPassword,
    required String newPasswordConfirm,
  }) async {
    final cleanupVersion = sessionTokens.beginLifecycle();

    // Block restoration before sending the reset confirmation.
    await sessionTokens.suppressRestoration(cleanupVersion);
    sessionTokens.requireCurrent(cleanupVersion);

    final response = await _apiClient.post(
      ApiConfig.passwordResetConfirmEndpoint,
      data: {
        'uid': uid.trim(),
        'token': token.trim(),
        'new_password': newPassword,
        'new_password_confirm': newPasswordConfirm,
      },
    );

    sessionTokens.requireCurrent(cleanupVersion);

    if (response.statusCode != 200) {
      throw ApiException(
        'The server did not confirm the password-reset result.',
        statusCode: response.statusCode,
      );
    }

    var message = 'Password reset successful. Log in using the new password.';

    try {
      final parsedMessage = _messageFromResponse(response.data);

      if (parsedMessage.trim().isNotEmpty) {
        message = parsedMessage;
      }
    } catch (_) {
      // HTTP 200 already confirmed the password reset.
      // A display-message parsing error must not change that outcome.
    }

    var localTokensCleared = false;

    if (sessionTokens.isCurrent(cleanupVersion)) {
      _pendingResetCleanupVersion = cleanupVersion;
      localTokensCleared = await retryPasswordResetTokenCleanup();
    }

    return PasswordResetResult(
      message: message,
      localTokensCleared: localTokensCleared,
    );
  }

  Future<bool> retryPasswordResetTokenCleanup() async {
    final version = _pendingResetCleanupVersion;

    if (version == null || !sessionTokens.isCurrent(version)) {
      return false;
    }

    try {
      final cleared = await sessionTokens.clearCredentials(version);

      if (!sessionTokens.isCurrent(version)) {
        return false;
      }

      if (cleared && _pendingResetCleanupVersion == version) {
        _pendingResetCleanupVersion = null;
      }

      return cleared;
    } on ObsoleteSessionOperation {
      return false;
    } catch (_) {
      return false;
    }
  }

  Map<String, dynamic> _responseMap(dynamic data) {
    if (data is! Map) {
      throw const ApiException('The server returned an unexpected response.');
    }

    return Map<String, dynamic>.from(data);
  }

  String _messageFromResponse(dynamic data) {
    final responseData = _responseMap(data);
    final message = responseData['message'];

    if (message is String && message.trim().isNotEmpty) {
      return message;
    }

    throw const ApiException('The server returned an unexpected response.');
  }
}
