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
}) => DriverRequestInfo(
  id: 91,
  vehicleId: 7,
  reportId: 4,
  vehicleLabel: 'Toyota Corolla · RA-TEST-91',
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
  paymentEligible: false,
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
    final service = _RequestsService()..results = [_request(status: 'matched')];
    await _pumpRequests(tester, service);

    expect(find.text('New (1)'), findsOneWidget);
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
