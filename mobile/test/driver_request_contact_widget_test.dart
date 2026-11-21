import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/driver/my_requests_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/driver_requests_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

class _RequestsService extends DriverRequestsService {
  _RequestsService() : super(ApiClient(const TokenStorageService()));

  List<DriverRequestInfo> results = [];
  int readCount = 0;

  @override
  Future<List<DriverRequestInfo>> listRequests() async {
    readCount++;
    return results;
  }

  @override
  Future<DriverRequestInfo> requestDetail(int id) async =>
      results.singleWhere((request) => request.id == id);
}

const _acceptedGarage = DriverRequestProvider(
  name: 'RoadAssist Test Garage',
  phone: '0770000000',
  area: 'Colombo',
  type: 'Garage',
);

DriverRequestInfo _request({
  required String status,
  DriverRequestProvider? provider,
  DriverAssignedMechanic? assignedMechanic,
  String? paymentStatus,
  String? vehicleType = 'car',
}) => DriverRequestInfo(
  id: 91,
  vehicleId: 7,
  reportId: 4,
  vehicleLabel: 'Toyota Corolla · RA-TEST-91',
  vehicleType: vehicleType,
  categoryName: 'Starting and battery',
  issueDescription: 'Vehicle does not start',
  status: status,
  statusLabel: status == 'matched' ? 'Matched' : 'Accepted',
  assistanceType: 'assessment',
  urgency: 'High',
  address: 'Near the entrance',
  latitude: 6.9,
  longitude: 79.9,
  driverNotes: '',
  requestedAt: null,
  provider: provider,
  assignedMechanic: assignedMechanic,
  paymentEligible: status == 'completed',
  paymentStatus: paymentStatus,
  history: const [],
);

Future<void> _pumpRequests(
  WidgetTester tester,
  _RequestsService service,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: MyRequestsScreen(
            service: service,
            isSessionCurrent: () => true,
            onReportBreakdown: () {},
            onBackToHome: () {},
            onActionBusyChanged: (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Pending offer has no garage contact or dialer action', (
    tester,
  ) async {
    final service = _RequestsService()
      ..results = [_request(status: 'matched', vehicleType: 'motorcycle')];
    await _pumpRequests(tester, service);

    expect(find.text('New (1)'), findsOneWidget);
    final vehicleIcon = find.byKey(const Key('driver_request_vehicle_icon_91'));
    expect(vehicleIcon, findsOneWidget);
    expect(find.descendant(
      of: vehicleIcon,
      matching: find.byIcon(Icons.two_wheeler_outlined),
    ), findsOneWidget);
    expect(find.text(_acceptedGarage.name), findsNothing);
    expect(
      find.byKey(const Key('driver_request_call_provider_91')),
      findsNothing,
    );
  });

  testWidgets('Accepted garage is available before opening details', (
    tester,
  ) async {
    final service = _RequestsService()
      ..results = [_request(status: 'accepted', provider: _acceptedGarage)];
    await _pumpRequests(tester, service);
    await tester.tap(find.text('Active (1)'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('driver_request_open_91')), findsOneWidget);
    expect(
      find.byKey(const Key('driver_request_provider_name_91')),
      findsOneWidget,
    );
    expect(find.text(_acceptedGarage.name), findsOneWidget);
    expect(find.text(_acceptedGarage.phone), findsOneWidget);
    expect(
      find.byKey(const Key('driver_request_call_provider_91')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('driver_request_detail_panel')), findsNothing);
  });

  testWidgets('Tracking appears only on the way and is hidden after arrival', (
    tester,
  ) async {
    const mechanic = DriverAssignedMechanic(
      name: 'Test Mechanic',
      phone: '0771234567',
      liveLocationUrl: 'https://maps.app.goo.gl/TestShare45678',
    );
    final service = _RequestsService()
      ..results = [
        _request(
          status: 'accepted',
          provider: _acceptedGarage,
          assignedMechanic: mechanic,
        ),
      ];
    await _pumpRequests(tester, service);
    await tester.tap(find.text('Active (1)'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('driver_track_mechanic_91')), findsNothing);
    expect(find.byKey(const Key('driver_call_mechanic_91')), findsOneWidget);
    expect(find.text('Call Mechanic'), findsNothing);
    expect(find.text('0771234567'), findsOneWidget);

    service.results = [
      _request(
        status: 'on_the_way',
        provider: _acceptedGarage,
        assignedMechanic: mechanic,
      ),
    ];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('driver_track_mechanic_91')), findsOneWidget);

    service.results = [
      _request(
        status: 'arrived',
        provider: _acceptedGarage,
        assignedMechanic: mechanic,
      ),
    ];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('driver_track_mechanic_91')), findsNothing);
    expect(find.byKey(const Key('driver_call_mechanic_91')), findsOneWidget);
  });

  for (final payment in ['pending', 'paid']) {
    testWidgets('Completed $payment shows mechanic only inside Done details, without tracking',
        (tester) async {
      const mechanic = DriverAssignedMechanic(
        name: 'Fictional Completed Mechanic',
        phone: '0771234567',
        // Malformed future server responses must not reveal a tracking action.
        liveLocationUrl: 'https://maps.app.goo.gl/DoNotShow456',
      );
      final service = _RequestsService()
        ..results = [
          _request(
            status: 'completed',
            paymentStatus: payment,
            provider: _acceptedGarage,
            assignedMechanic: mechanic,
          ),
        ];
      await _pumpRequests(tester, service);
      await tester.tap(find.text('Done (1)'));
      await tester.pumpAndSettle();

      expect(find.text('Fictional Completed Mechanic'), findsNothing);
      expect(find.byKey(const Key('driver_track_mechanic_91')), findsNothing);
      final detailsButton = find.byKey(const Key('driver_request_open_91'));
      await tester.ensureVisible(detailsButton);
      await tester.tap(detailsButton);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('driver_assigned_mechanic_name_91')),
          findsOneWidget);
      expect(find.byKey(const Key('driver_assigned_mechanic_phone_91')),
          findsOneWidget);
      expect(find.byKey(const Key('driver_track_mechanic_91')), findsNothing);
      expect(find.textContaining('Location not updating?'), findsNothing);
      expect(find.textContaining('https://maps.app.goo.gl'), findsNothing);
    });
  }

  testWidgets('Garage acceptance appears automatically in Active requests', (
    tester,
  ) async {
    final service = _RequestsService()..results = [_request(status: 'matched')];
    await _pumpRequests(tester, service);
    expect(find.text('New (1)'), findsOneWidget);

    service.results = [_request(status: 'accepted', provider: _acceptedGarage)];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(service.readCount, greaterThanOrEqualTo(2));
    expect(find.text('Active (1)'), findsOneWidget);
    expect(find.text(_acceptedGarage.name), findsOneWidget);
    expect(
      find.byKey(const Key('driver_request_call_provider_91')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('driver_request_detail_panel')), findsNothing);
  });
}
