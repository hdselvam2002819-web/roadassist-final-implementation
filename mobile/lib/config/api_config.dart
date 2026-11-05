class ApiConfig {
  ApiConfig._();

  static const String baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );

  // General API endpoint
  static const String healthEndpoint = '/api/health/';

  // Authentication endpoints
  static const String registerEndpoint = '/api/auth/register/';
  static const String loginEndpoint = '/api/auth/login/';
  static const String meEndpoint = '/api/auth/me/';
  static const String tokenRefreshEndpoint = '/api/auth/token/refresh/';
  static const String logoutEndpoint = '/api/auth/logout/';

  // Email verification endpoints
  static const String verifyEmailEndpoint = '/api/auth/verify-email/';
  static const String resendVerificationEndpoint =
      '/api/auth/resend-verification/';

  // Password reset endpoints
  static const String passwordResetRequestEndpoint =
      '/api/auth/password-reset/request/';
  static const String passwordResetConfirmEndpoint =
      '/api/auth/password-reset/confirm/';

  // Profile image endpoint
  static const String profileImageEndpoint = '/api/auth/profile-image/';

  // Driver vehicle endpoints
  static const String vehiclesEndpoint = '/api/vehicles/';

  static String vehicleDetailEndpoint(int id) {
    if (id <= 0) {
      throw ArgumentError.value(id, 'id', 'Must be positive.');
    }

    return '$vehiclesEndpoint$id/';
  }

  static final RegExp _vehicleDetailPath = RegExp(
    r'^/api/vehicles/[1-9][0-9]*/$',
  );

  // Public endpoints must not receive a stored access token.
  static const Set<String> _publicEndpoints = {
    healthEndpoint,
    registerEndpoint,
    loginEndpoint,
    tokenRefreshEndpoint,
    verifyEmailEndpoint,
    resendVerificationEndpoint,
    passwordResetRequestEndpoint,
    passwordResetConfirmEndpoint,
  };

  static bool isPublicEndpoint(String path) {
    return _publicEndpoints.contains(path);
  }

  // Only explicitly approved protected GET endpoints may
  // receive automatic JWT renewal and one bounded retry.
  static const Set<String> _autoRefreshGetEndpoints = {
    meEndpoint,
    vehiclesEndpoint,
  };

  static bool isAutoRefreshGetEndpoint(String path) {
    return _autoRefreshGetEndpoints.contains(path) ||
        _vehicleDetailPath.firstMatch(path)?.group(0) == path;
  }

  // Network timeouts
  static const Duration connectTimeout = Duration(seconds: 10);
  static const Duration receiveTimeout = Duration(seconds: 30);
  static const Duration sendTimeout = Duration(seconds: 10);
}
