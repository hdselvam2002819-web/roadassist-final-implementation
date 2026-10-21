import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';

void main() {
  group('RoadAssist API configuration', () {
    test('API configuration is available', () {
      expect(ApiConfig.baseUrl, isNotEmpty);
      expect(
        ApiConfig.healthEndpoint,
        '/api/health/',
      );
    });

    test('public endpoints are classified correctly', () {
      final publicEndpoints = [
        ApiConfig.healthEndpoint,
        ApiConfig.registerEndpoint,
        ApiConfig.loginEndpoint,
        ApiConfig.tokenRefreshEndpoint,
        ApiConfig.verifyEmailEndpoint,
        ApiConfig.resendVerificationEndpoint,
        ApiConfig.passwordResetRequestEndpoint,
        ApiConfig.passwordResetConfirmEndpoint,
      ];

      for (final endpoint in publicEndpoints) {
        expect(
          ApiConfig.isPublicEndpoint(endpoint),
          isTrue,
          reason: '$endpoint should not receive an access token.',
        );
      }
    });

    test('authenticated endpoints remain protected', () {
      final protectedEndpoints = [
        ApiConfig.meEndpoint,
        ApiConfig.logoutEndpoint,
        ApiConfig.profileImageEndpoint,
      ];

      for (final endpoint in protectedEndpoints) {
        expect(
          ApiConfig.isPublicEndpoint(endpoint),
          isFalse,
          reason: '$endpoint should receive an access token.',
        );
      }
    });
  });
}
