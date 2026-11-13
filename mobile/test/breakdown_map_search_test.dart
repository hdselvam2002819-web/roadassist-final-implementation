import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:roadassist_mobile/screens/driver/breakdown_location_picker.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';
import 'package:roadassist_mobile/services/map_place_search_service.dart';

class _NoGpsGateway implements DriverLocationGateway {
  int reads = 0;
  @override
  Future<bool> servicesEnabled() async => false;
  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.denied;
  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.denied;
  @override
  Future<DriverLocationReading> readCurrentLocation() {
    reads++;
    throw StateError('GPS must not be called');
  }

  @override
  Future<LocationAccuracyStatus> readAccuracyStatus() async =>
      LocationAccuracyStatus.unknown;
}

Future<void> _mount(
  WidgetTester tester, {
  required _NoGpsGateway gps,
  required MapPlaceSearchService search,
  required void Function(BreakdownLocationSelection) onConfirmed,
  bool Function()? isCurrent,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: BreakdownLocationPicker(
            locationService: DriverLocationService(gateway: gps),
            searchService: search,
            isSessionCurrent: isCurrent ?? () => true,
            onConfirmed: onConfirmed,
            tileLayerOverride: const ColoredBox(color: Color(0xFFEAEAEA)),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  await tester.ensureVisible(f);
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Map<String, Object?> _data() => {
  'features': [
    {
      'geometry': {
        'coordinates': [79.835, 7.208],
      },
      'properties': {'name': 'Negombo', 'country': 'Sri Lanka'},
    },
  ],
};

void main() {
  test('Unnamed pins have neutral descriptions and retain coordinates', () {
    const searched = BreakdownLocationSelection(
      latitude: 6.914,
      longitude: 79.965,
      source: BreakdownLocationSource.map,
      placeLabel: 'Fixture searched place',
    );
    const manual = BreakdownLocationSelection(
      latitude: 6.914,
      longitude: 79.965,
      source: BreakdownLocationSource.map,
    );
    const gps = BreakdownLocationSelection(
      latitude: 6.914,
      longitude: 79.965,
      source: BreakdownLocationSource.gps,
    );

    expect(searched.displayLabel, 'Fixture searched place');
    expect(manual.displayLabel, 'Coordinates: 6.914000, 79.965000');
    expect(gps.displayLabel, 'Coordinates: 6.914000, 79.965000');
    expect(manual.selectedPlaceLabel, isNull);
    expect(gps.selectedPlaceLabel, isNull);
    for (final selection in [searched, manual, gps]) {
      expect(selection.coordinateLabel, '6.914000, 79.965000');
    }
  });

  testWidgets(
    'Search is collapsed and no GPS or search network call on mount',
    (tester) async {
      final gps = _NoGpsGateway();
      var searches = 0;
      final search = MapPlaceSearchService(
        fetch: (_) async {
          searches++;
          return _data();
        },
      );
      await _mount(tester, gps: gps, search: search, onConfirmed: (_) {});
      expect(find.byKey(const Key('breakdown_toggle_search')), findsOneWidget);
      expect(find.byKey(const Key('breakdown_search_field')), findsNothing);
      expect(searches, 0);
      expect(gps.reads, 0);
    },
  );

  testWidgets(
    'Search result moves manual pin but never confirms automatically',
    (tester) async {
      final gps = _NoGpsGateway();
      var searches = 0;
      final search = MapPlaceSearchService(
        fetch: (_) async {
          searches++;
          return _data();
        },
      );
      final confirmed = <BreakdownLocationSelection>[];
      await _mount(
        tester,
        gps: gps,
        search: search,
        onConfirmed: confirmed.add,
      );
      await _tap(tester, 'breakdown_toggle_search');
      expect(searches, 0);
      await tester.enterText(
        find.byKey(const Key('breakdown_search_field')),
        'Negombo',
      );
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(
        find.byKey(const Key('breakdown_search_result_0')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('breakdown_location_pin')), findsNothing);
      await _tap(tester, 'breakdown_search_result_0');
      expect(find.byKey(const Key('breakdown_location_pin')), findsOneWidget);
      expect(
        find.byKey(const Key('breakdown_location_place_label')),
        findsOneWidget,
      );
      expect(find.text('Negombo, Sri Lanka'), findsOneWidget);
      expect(confirmed, isEmpty);
      await _tap(tester, 'breakdown_confirm_location');
      expect(confirmed.single.source, BreakdownLocationSource.map);
      expect(confirmed.single.latitude, 7.208);
      expect(confirmed.single.longitude, 79.835);
      expect(confirmed.single.placeLabel, 'Negombo, Sri Lanka');
      expect(gps.reads, 0);
    },
  );

  testWidgets(
    'Failed search keeps existing map selection, with manual fallback',
    (tester) async {
      final gps = _NoGpsGateway();
      final search = MapPlaceSearchService(
        fetch: (_) async {
          throw StateError('Hidden low-level provider error');
        },
      );
      final confirmed = <BreakdownLocationSelection>[];
      await _mount(
        tester,
        gps: gps,
        search: search,
        onConfirmed: confirmed.add,
      );
      final map = find.byKey(const Key('breakdown_location_map'));
      await tester.ensureVisible(map);
      await tester.tapAt(tester.getCenter(map) + const Offset(55, 20));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('breakdown_location_pin')), findsOneWidget);
      await _tap(tester, 'breakdown_toggle_search');
      await tester.enterText(
        find.byKey(const Key('breakdown_search_field')),
        'Negombo',
      );
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      expect(find.textContaining('Search is unavailable'), findsOneWidget);
      expect(find.textContaining('Hidden low-level'), findsNothing);
      expect(find.byKey(const Key('breakdown_location_pin')), findsOneWidget);
      await _tap(tester, 'breakdown_confirm_location');
      expect(confirmed.single.source, BreakdownLocationSource.map);
    },
  );

  testWidgets(
    'Typing triggers suggestions only after three characters and debounce',
    (tester) async {
      final gps = _NoGpsGateway();
      var searches = 0;
      final search = MapPlaceSearchService(
        fetch: (_) async {
          searches++;
          return _data();
        },
      );
      await _mount(tester, gps: gps, search: search, onConfirmed: (_) {});
      await _tap(tester, 'breakdown_toggle_search');
      final input = find.byKey(const Key('breakdown_search_field'));
      await tester.enterText(input, 'Co');
      await tester.pump(const Duration(milliseconds: 750));
      expect(searches, 0);
      await tester.enterText(input, 'Colombo');
      await tester.pump(const Duration(milliseconds: 300));
      expect(searches, 0);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(
        find.byKey(const Key('breakdown_search_result_0')),
        findsOneWidget,
      );
      expect(gps.reads, 0);
    },
  );

  testWidgets('Outdated search response cannot replace a newer query or pin', (
    tester,
  ) async {
    final gps = _NoGpsGateway();
    final pending = Completer<Object?>();
    var searches = 0;
    final search = MapPlaceSearchService(
      fetch: (_) {
        searches++;
        return pending.future;
      },
    );
    final confirmed = <BreakdownLocationSelection>[];
    await _mount(tester, gps: gps, search: search, onConfirmed: confirmed.add);
    await _tap(tester, 'breakdown_toggle_search');
    final input = find.byKey(const Key('breakdown_search_field'));
    await tester.enterText(input, 'Colombo');
    await tester.pump(const Duration(milliseconds: 700));
    expect(searches, 1);
    await tester.enterText(input, 'Negombo');
    pending.complete(_data());
    await tester.pump();
    expect(find.byKey(const Key('breakdown_search_result_0')), findsNothing);
    await _tap(tester, 'breakdown_toggle_search');
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const Key('breakdown_search_field')), findsNothing);
    expect(confirmed, isEmpty);
  });

  testWidgets('Zoom buttons control camera without selecting a location', (
    tester,
  ) async {
    final gps = _NoGpsGateway();
    await _mount(
      tester,
      gps: gps,
      search: MapPlaceSearchService(fetch: (_) async => _data()),
      onConfirmed: (_) {},
    );
    final map = tester.widget<FlutterMap>(
      find.byKey(const Key('breakdown_location_map')),
    );
    final controller = map.mapController!;
    final initial = controller.camera.zoom;
    await _tap(tester, 'breakdown_zoom_in');
    expect(controller.camera.zoom, greaterThan(initial));
    await _tap(tester, 'breakdown_zoom_out');
    expect(controller.camera.zoom, closeTo(initial, 0.01));
    expect(find.byKey(const Key('breakdown_location_pin')), findsNothing);
    expect(gps.reads, 0);
  });
  testWidgets('Manual map correction clears a searched place name', (
    tester,
  ) async {
    final gps = _NoGpsGateway();
    final search = MapPlaceSearchService(fetch: (_) async => _data());
    final confirmed = <BreakdownLocationSelection>[];
    await _mount(tester, gps: gps, search: search, onConfirmed: confirmed.add);

    await _tap(tester, 'breakdown_toggle_search');
    await tester.enterText(
      find.byKey(const Key('breakdown_search_field')),
      'Negombo',
    );
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    await _tap(tester, 'breakdown_search_result_0');
    expect(
      find.byKey(const Key('breakdown_location_place_label')),
      findsOneWidget,
    );

    final map = find.byKey(const Key('breakdown_location_map'));
    await tester.ensureVisible(map);
    await tester.tapAt(tester.getCenter(map) + const Offset(65, 30));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('breakdown_location_place_label')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('breakdown_location_description')),
      findsOneWidget,
    );
    expect(find.textContaining('Coordinates:'), findsWidgets);
    await _tap(tester, 'breakdown_confirm_location');
    expect(confirmed.single.placeLabel, isNull);
    expect(gps.reads, 0);
  });
}
