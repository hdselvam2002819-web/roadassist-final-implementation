class ApiConfig {
  ApiConfig._();

  static const String baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );

  static const String healthEndpoint = '/api/health/';
  static const String registerEndpoint = '/api/auth/register/';
  static const String loginEndpoint = '/api/auth/login/';
  static const String meEndpoint = '/api/auth/me/';
  static const String tokenRefreshEndpoint = '/api/auth/token/refresh/';
  static const String logoutEndpoint = '/api/auth/logout/';
  static const String verifyEmailEndpoint = '/api/auth/verify-email/';
  static const String resendVerificationEndpoint =
      '/api/auth/resend-verification/';
  static const String passwordResetRequestEndpoint =
      '/api/auth/password-reset/request/';
  static const String passwordResetConfirmEndpoint =
      '/api/auth/password-reset/confirm/';
  static const String profileImageEndpoint = '/api/auth/profile-image/';
  static const String vehiclesEndpoint = '/api/vehicles/';

  static String vehicleDetailEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '$vehiclesEndpoint$id/';
  }

  static final RegExp _vehicleDetailPath = RegExp(
    r'^/api/vehicles/[1-9][0-9]*/$',
  );

  static const String diagnosticCategoriesEndpoint =
      '/api/diagnostics/v1/categories/';
  static const String diagnosticQuestionsEndpoint =
      '/api/diagnostics/v1/questions/';
  static const String diagnosticTroubleshootEndpoint =
      '/api/diagnostics/v1/troubleshoot/';
  static const String diagnosticSkipEndpoint = '/api/diagnostics/v1/skip/';

  // The legacy category GET is a reference catalog, not legacy troubleshooting.
  // Provider capability creation needs the server-assigned category IDs.
  static const String providerIssueCategoriesEndpoint =
      '/api/diagnostics/categories/';

  static const String serviceRequestsEndpoint = '/api/service-requests/';
  static const String assistanceEligibilityEndpoint =
      '${serviceRequestsEndpoint}eligibility/';

  static String paymentCheckoutEndpoint(int requestId) {
    if (requestId <= 0) throw ArgumentError.value(requestId, 'requestId');
    return '/api/payments/requests/$requestId/checkout/';
  }


  static String serviceRequestDetailEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '$serviceRequestsEndpoint$id/';
  }

  static String serviceRequestCancelEndpoint(int id) =>
      '${serviceRequestDetailEndpoint(id)}cancel/';

  static String serviceRequestConfirmCompletionEndpoint(int id) =>
      '${serviceRequestDetailEndpoint(id)}confirm-completion/';

  static final RegExp _serviceRequestDetailPath = RegExp(
    r'^/api/service-requests/[1-9][0-9]*/$',
  );

  // Provider-owned business and job endpoints.
  static const String providerProfileEndpoint = '/api/providers/profile/';
  static const String providerAvailabilityEndpoint =
      '/api/providers/availability/';
  static const String providerLocationEndpoint = '/api/providers/location/';
  static const String providerCapabilitiesEndpoint =
      '/api/providers/capabilities/';
  static const String providerCapabilityOptionsEndpoint =
      '/api/providers/capabilities/options/';
  static const String providerCapabilityBatchEndpoint =
      '/api/providers/capabilities/batch/';

  static String providerCapabilityDetailEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '$providerCapabilitiesEndpoint$id/';
  }

  static const String providerIncomingEndpoint =
      '${serviceRequestsEndpoint}provider/incoming/';
  static const String providerAssignedEndpoint =
      '${serviceRequestsEndpoint}provider/assigned/';

  static String providerMatchAcceptEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '${serviceRequestsEndpoint}provider/matches/$id/accept/';
  }

  static String providerMatchRejectEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '${serviceRequestsEndpoint}provider/matches/$id/reject/';
  }

  static String providerAssignedDetailEndpoint(int id) {
    if (id <= 0) throw ArgumentError.value(id, 'id', 'Must be positive.');
    return '$providerAssignedEndpoint$id/';
  }

  static String providerAssignedStatusEndpoint(int id) =>
      '${providerAssignedDetailEndpoint(id)}status/';

  static String providerAssignedChargeEndpoint(int id) =>
      '${providerAssignedDetailEndpoint(id)}charge/';

  static final RegExp _providerAssignedDetailPath = RegExp(
    r'^/api/service-requests/provider/assigned/[1-9][0-9]*/$',
  );
  static final RegExp _providerCapabilityDetailPath = RegExp(
    r'^/api/providers/capabilities/[1-9][0-9]*/$',
  );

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

  static bool isPublicEndpoint(String path) => _publicEndpoints.contains(path);

  // Only GETs on these exact paths may be replayed after JWT renewal.
  // All mutations deliberately remain one-shot; never auto-retry them.
  static const Set<String> _autoRefreshGetEndpoints = {
    meEndpoint,
    vehiclesEndpoint,
    diagnosticCategoriesEndpoint,
    diagnosticQuestionsEndpoint,
    serviceRequestsEndpoint,
    assistanceEligibilityEndpoint,
    providerIssueCategoriesEndpoint,
    providerProfileEndpoint,
    providerCapabilitiesEndpoint,
    providerCapabilityOptionsEndpoint,
    providerIncomingEndpoint,
    providerAssignedEndpoint,
  };

  static bool isAutoRefreshGetEndpoint(String path) =>
      _autoRefreshGetEndpoints.contains(path) ||
      _vehicleDetailPath.hasMatch(path) ||
      _serviceRequestDetailPath.hasMatch(path) ||
      _providerAssignedDetailPath.hasMatch(path) ||
      _providerCapabilityDetailPath.hasMatch(path);

  static const Duration connectTimeout = Duration(seconds: 10);
  static const Duration receiveTimeout = Duration(seconds: 30);
  static const Duration sendTimeout = Duration(seconds: 10);
}
