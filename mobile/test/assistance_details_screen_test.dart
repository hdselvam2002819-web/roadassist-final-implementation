import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:roadassist_mobile/screens/driver/assistance_details_screen.dart';
import 'package:roadassist_mobile/screens/driver/breakdown_location_picker.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';

final _now = DateTime.utc(2026, 11, 11, 0, 0);

class _Gateway implements DriverLocationGateway {
  LocationPermission permission = LocationPermission.whileInUse;
  int reads = 0;
  Future<DriverLocationReading>? delayedRead;

  @override
  Future<bool> servicesEnabled() async => true;
  @override
  Future<LocationPermission> checkPermission() async => permission;
  @override
  Future<LocationPermission> requestPermission() async => permission;
  @override
  Future<DriverLocationReading> readCurrentLocation() {
    reads++;
    return delayedRead ??
        Future.value(
          DriverLocationReading(
            latitude: 6.915,
            longitude: 79.97,
            accuracyMeters: 12,
            recordedAt: _now,
          ),
        );
  }

  @override
  Future<LocationAccuracyStatus> readAccuracyStatus() async =>
      LocationAccuracyStatus.precise;
}

class _Harness {
  final gateway = _Gateway();
  final confirmed = <AssistanceDetailsDraft>[];
  final current = ValueNotifier<bool>(true);
  int backToChoice = 0;

  Future<void> mount(
    WidgetTester tester, {
    bool requireProblemDescription = true,
    String initialProblemDescription = '',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: current,
            builder: (context, valid, _) => SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: AssistanceDetailsScreen(
                  vehicleId: 17,
                  categoryCode: 'battery',
                  vehicleLabel: 'ABC-1234 — Toyota Aqua',
                  categoryLabel: 'Starting and battery',
                  locationService: DriverLocationService(
                    gateway: gateway,
                    clock: () => _now,
                  ),
                  isSessionCurrent: () => current.value,
                  onBackToChoice: () => backToChoice++,
                  onDetailsConfirmed: confirmed.add,
                  requireProblemDescription: requireProblemDescription,
                  initialProblemDescription: initialProblemDescription,
                  tileLayerOverride: const ColoredBox(color: Color(0xFFEEEEEE)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> gps(WidgetTester tester) async {
    await _tap(tester, 'breakdown_detect_button');
    await _tap(tester, 'breakdown_confirm_location');
  }

  Future<void> fill(
    WidgetTester tester, {
    String description = 'Engine did not start after stopping.',
    String address = 'Near the town bus stand.',
    String notes = 'Parked on the left shoulder.',
  }) async {
    await tester.enterText(
      find.byKey(const Key('assistance_problem_description')),
      description,
    );
    await tester.enterText(
      find.byKey(const Key('assistance_breakdown_address')),
      address,
    );
    await tester.enterText(
      find.byKey(const Key('assistance_driver_notes')),
      notes,
    );
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapMap(WidgetTester tester) async {
  final map = find.byKey(const Key('breakdown_location_map'));
  await tester.ensureVisible(map);
  await tester.tapAt(tester.getCenter(map) + const Offset(65, 30));
  // flutter_map defers a single tap while checking for a double tap.
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Search name survives review and unchanged pin reopening', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    const selection = BreakdownLocationSelection(
      latitude: 6.914,
      longitude: 79.965,
      source: BreakdownLocationSource.map,
      placeLabel: 'Fixture searched place',
    );

    tester
        .widget<BreakdownLocationPicker>(
          find.byKey(const Key('assistance_embedded_location_picker')),
        )
        .onConfirmed(selection);
    await tester.pumpAndSettle();

    await h.fill(tester, address: 'Near the entrance.');
    await _tap(tester, 'assistance_review_button');

    expect(find.text('Fixture searched place'), findsOneWidget);
    expect(find.textContaining('6.914000, 79.965000'), findsNothing);
    expect(
      find.text('Additional landmark (driver-entered): Near the entrance.'),
      findsOneWidget,
    );

    await _tap(tester, 'assistance_edit_location');
    final reopened = tester.widget<BreakdownLocationPicker>(
      find.byKey(const Key('assistance_embedded_location_picker')),
    );
    expect(reopened.initialSelection, same(selection));

    await _tap(tester, 'breakdown_confirm_location');
    await _tap(tester, 'assistance_review_button');
    await _tap(tester, 'assistance_location_acknowledgement');
    await _tap(tester, 'assistance_confirm_details');

    expect(h.confirmed.single.location, same(selection));
    expect(h.confirmed.single.breakdownAddress, 'Near the entrance.');
    expect(h.confirmed.single.assistanceType, 'assessment');
  });

  testWidgets('Starts without GPS calls or a fabricated breakdown pin', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    expect(h.gateway.reads, 0);
    expect(
      find.byKey(const Key('breakdown_location_unselected')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('assistance_review_button')), findsNothing);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('GPS location is reviewed before the details form opens', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _tap(tester, 'breakdown_detect_button');
    expect(h.gateway.reads, 1);
    expect(find.byKey(const Key('assistance_breakdown_address')), findsNothing);
    await _tap(tester, 'breakdown_confirm_location');
    expect(
      find.byKey(const Key('assistance_breakdown_address')),
      findsOneWidget,
    );
    expect(find.text('Coordinates: 6.915000, 79.970000'), findsOneWidget);
    expect(find.text('Technical location details'), findsNothing);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('Problem description and landmark are required on skip path', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);
    await _tap(tester, 'assistance_review_button');
    expect(find.textContaining('Describe what happened'), findsOneWidget);
    expect(find.byKey(const Key('assistance_confirm_details')), findsNothing);
    await tester.enterText(
      find.byKey(const Key('assistance_problem_description')),
      'Car stopped unexpectedly.',
    );
    await _tap(tester, 'assistance_review_button');
    expect(find.textContaining('Enter a road, landmark'), findsOneWidget);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('Driver must actively acknowledge final details; callback once', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);
    await h.fill(tester);
    await _tap(tester, 'assistance_review_button');
    expect(
      find.textContaining('No assistance request has been sent yet'),
      findsOneWidget,
    );
    final confirm = find.byKey(const Key('assistance_confirm_details'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await _tap(tester, 'assistance_location_acknowledgement');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await _tap(tester, 'assistance_confirm_details');
    expect(h.confirmed, hasLength(1));
    expect(h.confirmed.single.vehicleId, 17);
    expect(h.confirmed.single.categoryCode, 'battery');
    expect(h.confirmed.single.assistanceType, 'assessment');
    expect(h.confirmed.single.breakdownAddress, 'Near the town bus stand.');
    expect(h.confirmed.single.driverNotes, 'Parked on the left shoulder.');
    expect(
      find.byKey(const Key('assistance_details_confirmed')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('assistance_confirm_details')), findsNothing);
  });

  testWidgets('Fixed assessment and trimmed text appear in final draft', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);

    expect(find.byType(SegmentedButton<String>), findsNothing);
    expect(find.byKey(const Key('assistance_type_selector')), findsNothing);
    expect(find.text('Roadside assistance / assessment'), findsOneWidget);
    expect(find.text('Recovery / towing'), findsNothing);

    await h.fill(
      tester,
      description: '  Vehicle will not move.  ',
      address: '  Near the bridge.  ',
      notes: '  Parked safely.  ',
    );
    await _tap(tester, 'assistance_review_button');
    expect(
      find.text('Assistance: Roadside assistance / assessment'),
      findsOneWidget,
    );
    await _tap(tester, 'assistance_location_acknowledgement');
    await _tap(tester, 'assistance_confirm_details');

    expect(h.confirmed.single.assistanceType, 'assessment');
    expect(h.confirmed.single.problemDescription, 'Vehicle will not move.');
    expect(h.confirmed.single.breakdownAddress, 'Near the bridge.');
    expect(h.confirmed.single.driverNotes, 'Parked safely.');
  });

  testWidgets('Manual map location is retained and flagged for review', (
    tester,
  ) async {
    final h = _Harness()..gateway.permission = LocationPermission.deniedForever;
    await h.mount(tester);
    await _tap(tester, 'breakdown_detect_button');
    await _tapMap(tester);
    await _tap(tester, 'breakdown_confirm_location');
    expect(
      find.byKey(const Key('assistance_location_accuracy_warning')),
      findsOneWidget,
    );
    await h.fill(tester);
    await _tap(tester, 'assistance_review_button');
    await _tap(tester, 'assistance_location_acknowledgement');
    await _tap(tester, 'assistance_confirm_details');
    expect(h.confirmed.single.location.source, BreakdownLocationSource.map);
    expect(h.confirmed.single.location.precision, isNull);
  });

  testWidgets('Edit details and map preserve draft without early callback', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);
    await h.fill(tester);
    await _tap(tester, 'assistance_review_button');
    await _tap(tester, 'assistance_edit_details');
    expect(
      tester
          .widget<TextField>(
            find.byKey(const Key('assistance_breakdown_address')),
          )
          .controller!
          .text,
      'Near the town bus stand.',
    );
    await _tap(tester, 'assistance_edit_location');
    expect(find.byKey(const Key('breakdown_location_picker')), findsOneWidget);
    await _tap(tester, 'breakdown_confirm_location');
    await _tap(tester, 'assistance_review_button');
    final confirm = find.byKey(const Key('assistance_confirm_details'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('Back follows review -> details -> location -> choice', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);
    await h.fill(tester);
    await _tap(tester, 'assistance_review_button');
    await _tap(tester, 'assistance_back_button');
    expect(
      find.byKey(const Key('assistance_breakdown_address')),
      findsOneWidget,
    );
    await _tap(tester, 'assistance_back_button');
    expect(find.byKey(const Key('breakdown_location_picker')), findsOneWidget);
    await _tap(tester, 'assistance_back_button');
    expect(h.backToChoice, 1);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('Obsolete account scope hides form and blocks confirmation', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.gps(tester);
    await h.fill(tester);
    await _tap(tester, 'assistance_review_button');
    h.current.value = false;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('assistance_details_screen')), findsNothing);
    expect(h.confirmed, isEmpty);
  });

  testWidgets('Guided path can use an existing report description', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(
      tester,
      requireProblemDescription: false,
      initialProblemDescription: 'Observed warning light before stopping.',
    );
    await h.gps(tester);
    await tester.enterText(
      find.byKey(const Key('assistance_breakdown_address')),
      'Near railway crossing.',
    );
    await _tap(tester, 'assistance_review_button');
    expect(find.byKey(const Key('assistance_confirm_details')), findsOneWidget);
    expect(h.confirmed, isEmpty);
  });
}
