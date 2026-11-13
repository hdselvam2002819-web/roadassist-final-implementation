import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/map_place_search_service.dart';

Map<String, Object?> _photonResults() => {
  'features': [
    {
      'geometry': {
        'coordinates': [79.835, 7.208],
      },
      'properties': {
        'name': 'Negombo',
        'state': 'Western Province',
        'country': 'Sri Lanka',
      },
    },
    {
      'geometry': {
        'coordinates': [200.0, 7.2],
      },
      'properties': {'name': 'Invalid longitude'},
    },
    {
      'geometry': {
        'coordinates': [79.9, 7.4],
      },
      'properties': {},
    },
  ],
};

void main() {
  test('No HTTP request happens during service construction', () async {
    var reads = 0;
    final service = MapPlaceSearchService(
      fetch: (url) async {
        reads++;
        return _photonResults();
      },
    );
    expect(service, isA<MapPlaceSearchService>());
    expect(reads, 0);
  });

  test('Explicit lookup sends only typed term and limits results', () async {
    final urls = <Uri>[];
    final service = MapPlaceSearchService(
      fetch: (url) async {
        urls.add(url);
        return _photonResults();
      },
    );
    final places = await service.search(' Negombo ');
    expect(urls, hasLength(1));
    expect(urls.single.host, 'photon.komoot.io');
    expect(urls.single.queryParameters['q'], 'Negombo');
    expect(urls.single.queryParameters['limit'], '5');
    expect(urls.single.queryParameters['countrycode'], 'LK');
    expect(urls.single.queryParameters.containsKey('lat'), isFalse);
    expect(places, hasLength(1));
    expect(places.single.label, contains('Negombo'));
    expect(places.single.latitude, 7.208);
    expect(places.single.longitude, 79.835);
  });

  test('Invalid search text cannot make network requests', () async {
    var reads = 0;
    final service = MapPlaceSearchService(
      fetch: (url) async {
        reads++;
        return _photonResults();
      },
    );
    await expectLater(service.search('  '), throwsFormatException);
    await expectLater(
      service.search('x'.padRight(121, 'x')),
      throwsFormatException,
    );
    expect(reads, 0);
  });

  test('Very rapid repeated search is bounded', () async {
    var reads = 0;
    final service = MapPlaceSearchService(
      fetch: (url) async {
        reads++;
        return _photonResults();
      },
    );
    await service.search('Negombo');
    await expectLater(service.search('Colombo'), throwsFormatException);
    expect(reads, 1);
  });

  test('Bad JSON structure is rejected, not invented', () async {
    final service = MapPlaceSearchService(fetch: (url) async => {'bad': []});
    await expectLater(service.search('Negombo'), throwsFormatException);
  });

  test('Zero results is valid and returns an empty list', () async {
    final service = MapPlaceSearchService(
      fetch: (url) async => {'features': []},
    );
    expect(await service.search('Unknown place'), isEmpty);
  });

  test('HTTP failure surfaces to UI for manual fallback', () async {
    final service = MapPlaceSearchService(
      fetch: (url) async {
        throw StateError('Do not show low-level details to the driver');
      },
    );
    await expectLater(service.search('Negombo'), throwsStateError);
  });

  test('Search results exclude places outside Sri Lanka', () async {
    final service = MapPlaceSearchService(
      fetch: (_) async => {
        'features': [
          {
            'geometry': {
              'coordinates': [-0.1276, 51.5072],
            },
            'properties': {
              'name': 'London',
              'countrycode': 'GB',
              'country': 'United Kingdom',
            },
          },
          {
            'geometry': {
              'coordinates': [79.8612, 6.9271],
            },
            'properties': {
              'name': 'Colombo',
              'countrycode': 'LK',
              'country': 'Sri Lanka',
            },
          },
          {
            'geometry': {
              'coordinates': [77.5946, 12.9716],
            },
            'properties': {
              'name': 'Bengaluru',
              'countrycode': 'IN',
              'country': 'India',
            },
          },
        ],
      },
    );

    final results = await service.search('City');

    expect(results, hasLength(1));
    expect(results.single.label, contains('Colombo'));
    expect(results.single.latitude, 6.9271);
    expect(results.single.longitude, 79.8612);
  });

  test(
    'Missing or conflicting country information is handled safely',
    () async {
      final service = MapPlaceSearchService(
        fetch: (_) async => {
          'features': [
            {
              'geometry': {
                'coordinates': [80.6337, 7.2906],
              },
              'properties': {'name': 'Kandy', 'country': 'Sri Lanka'},
            },
            {
              'geometry': {
                'coordinates': [79.9, 7.0],
              },
              'properties': {'name': 'Unknown country'},
            },
            {
              'geometry': {
                'coordinates': [-0.12, 51.50],
              },
              'properties': {
                'name': 'Conflicting location',
                'countrycode': 'GB',
                'country': 'Sri Lanka',
              },
            },
          ],
        },
      );

      final results = await service.search('Place');

      expect(results, hasLength(1));
      expect(results.single.label, contains('Kandy'));
    },
  );
}
