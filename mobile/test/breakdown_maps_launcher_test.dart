import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/breakdown_maps_launcher.dart';

void main() {
  const latitude = 6.911788;
  const longitude = 79.851054;

  test('map URL shows saved coordinates as a pin, not directions', () {
    final uri = breakdownMapUri(latitude, longitude);
    expect(uri.scheme, 'https');
    expect(uri.host, 'www.google.com');
    expect(uri.path, '/maps/search/');
    expect(uri.queryParameters['api'], '1');
    expect(uri.queryParameters['query'], '6.911788,79.851054');
    expect(uri.queryParameters.containsKey('destination'), isFalse);
    expect(uri.queryParameters.containsKey('travelmode'), isFalse);
    expect(uri.queryParameters.containsKey('query_place_id'), isFalse);
  });

  test('second saved breakdown pin is transmitted unchanged', () {
    final uri = breakdownMapUri(6.912115, 79.848968);
    expect(uri.queryParameters['query'], '6.912115,79.848968');
  });

  test(
    'Provider opens only the map pin URL, never driving directions',
    () async {
      final launched = <Uri>[];
      final opened = await openBreakdownInMaps(
        latitude,
        longitude,
        openUrl: (uri) async {
          launched.add(uri);
          return true;
        },
      );
      expect(opened, isTrue);
      expect(launched, hasLength(1));
      expect(launched.single.path, '/maps/search/');
      expect(launched.single.queryParameters['query'], '6.911788,79.851054');
      expect(
        launched.single.queryParameters.containsKey('destination'),
        isFalse,
      );
    },
  );

  test('map opening failure does not launch a different destination', () async {
    var calls = 0;
    final opened = await openBreakdownInMaps(
      latitude,
      longitude,
      openUrl: (_) async {
        calls++;
        return false;
      },
    );
    expect(opened, isFalse);
    expect(calls, 1);
  });

  test('invalid GPS coordinates fail closed', () async {
    var launched = false;
    final opened = await openBreakdownInMaps(
      91,
      longitude,
      openUrl: (_) async {
        launched = true;
        return true;
      },
    );
    expect(opened, isFalse);
    expect(launched, isFalse);
  });

  test('legacy directions helper remains available but unused', () {
    final uri = breakdownDirectionsUri(latitude, longitude);
    expect(uri.queryParameters['destination'], '6.911788,79.851054');
  });
}
