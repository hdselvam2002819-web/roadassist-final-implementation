import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/breakdown_maps_launcher.dart';

void main() {
  test('Maps intent uses the exact server-provided coordinates', () {
    final geo = breakdownGeoUri(6.914, 79.965);
    expect(geo.scheme, 'geo');
    expect(geo.queryParameters['q'], '6.914000,79.965000');
    final directions = breakdownDirectionsUri(6.914, 79.965);
    expect(directions.host, 'www.google.com');
    expect(directions.queryParameters['destination'], '6.914000,79.965000');
    expect(directions.queryParameters['travelmode'], 'driving');
  });

  test('Invalid coordinates are never launched', () {
    expect(() => breakdownGeoUri(double.nan, 79.965), throwsFormatException);
    expect(() => breakdownGeoUri(91, 79.965), throwsFormatException);
    expect(() => breakdownDirectionsUri(6.914, -181), throwsFormatException);
  });
}
