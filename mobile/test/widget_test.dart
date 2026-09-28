import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';

void main() {
  test('RoadAssist API configuration is available', () {
    expect(ApiConfig.baseUrl, isNotEmpty);
    expect(
      ApiConfig.healthEndpoint,
      '/api/health/',
    );
  });
}