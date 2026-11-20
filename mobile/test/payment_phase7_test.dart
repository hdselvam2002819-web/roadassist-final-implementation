import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/driver/my_requests_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/driver_requests_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

Response<dynamic> _response(int code, Object data) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/'),
  statusCode: code,
  data: data,
);

class _Api extends ApiClient {
  _Api() : super(const TokenStorageService());
  final paths = <String>[];
  Object checkout = {
    'payment_status': 'pending',
    'checkout_url': 'https://checkout.stripe.com/c/pay/fixture',
  };

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) async {
    paths.add(path);
    expect(data, isNull);
    return _response(200, checkout);
  }
}

DriverRequestInfo _request(
  String paymentStatus, {
  String? charge = '2500.00',
}) => DriverRequestInfo(
  id: 28,
  vehicleId: 17,
  reportId: 91,
  vehicleLabel: 'Toyota Aqua',
  categoryName: 'Starting and battery',
  issueDescription: 'Battery stopped working.',
  status: 'completed',
  statusLabel: 'Completed',
  assistanceType: 'assessment',
  urgency: 'Medium',
  address: 'Test location',
  latitude: 6.914,
  longitude: 79.965,
  driverNotes: '',
  requestedAt: DateTime.utc(2026, 11, 18),
  provider: const DriverRequestProvider(
    name: 'Demo Garage',
    phone: '0110000000',
    area: 'Test area',
    type: 'Garage',
  ),
  paymentEligible: paymentStatus == 'pending',
  paymentStatus: paymentStatus,
  finalServiceCharge: charge,
  serviceChargeCurrency: charge == null ? null : 'LKR',
  serviceChargeRevision: charge == null ? 0 : 1,
  workSummary: charge == null ? '' : 'Checked the battery.',
  history: const [],
);

class _Service extends DriverRequestsService {
  _Service() : super(_Api());
  DriverRequestInfo row = _request('pending');
  int checkoutCalls = 0;
  int detailCalls = 0;

  @override
  Future<List<DriverRequestInfo>> listRequests() async => [row];

  @override
  Future<DriverRequestInfo> requestDetail(int id) async {
    detailCalls++;
    return row;
  }

  @override
  Future<Uri> createCheckout(int requestId) async {
    checkoutCalls++;
    expect(requestId, 28);
    return Uri.parse('https://checkout.stripe.com/c/pay/fixture');
  }
}

Future<void> _show(
  WidgetTester tester,
  _Service service,
  Future<bool> Function(Uri) openCheckout,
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
            openCheckout: openCheckout,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.textContaining('Done ('));
  await tester.pumpAndSettle();
  final open = find.byKey(const Key('driver_request_open_28'));
  await tester.ensureVisible(open);
  await tester.tap(open);
  await tester.pumpAndSettle();
}

void main() {
  test(
    'Checkout never sends a price and only accepts a Stripe HTTPS URL',
    () async {
      final api = _Api();
      final service = DriverRequestsService(api);
      final uri = await service.createCheckout(28);
      expect(uri.host, 'checkout.stripe.com');
      expect(api.paths, ['/api/payments/requests/28/checkout/']);
      api.checkout = {
        'payment_status': 'pending',
        'checkout_url': 'https://example.com/redirect',
      };
      await expectLater(
        service.createCheckout(28),
        throwsA(isA<ApiException>()),
      );
      api.checkout = {
        'payment_status': 'paid',
        'checkout_url': 'https://checkout.stripe.com/c/pay/fixture',
      };
      await expectLater(
        service.createCheckout(28),
        throwsA(isA<ApiException>()),
      );
    },
  );

  testWidgets('Pending request offers explicit secure checkout only', (
    tester,
  ) async {
    final service = _Service();
    Uri? opened;
    await _show(tester, service, (url) async {
      opened = url;
      return true;
    });
    final pay = find.byKey(const Key('driver_request_pay_button'));
    expect(pay, findsOneWidget);
    await tester.ensureVisible(pay);
    await tester.tap(pay);
    await tester.pumpAndSettle();
    expect(service.checkoutCalls, 1);
    expect(opened?.host, 'checkout.stripe.com');
  });

  testWidgets('Failed browser launch offers a GET-only status check', (
    tester,
  ) async {
    final service = _Service();
    await _show(tester, service, (_) async => false);
    final pay = find.byKey(const Key('driver_request_pay_button'));
    await tester.ensureVisible(pay);
    await tester.tap(pay);
    await tester.pumpAndSettle();
    expect(service.checkoutCalls, 1);
    final check = find.byKey(const Key('driver_request_check_payment_status'));
    expect(check, findsOneWidget);
    expect(
      find.textContaining('Could not open the payment browser'),
      findsOneWidget,
    );
    final readsBefore = service.detailCalls;
    // Reconciliation must not create another Checkout session.
    service.row = _request('paid');
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(service.detailCalls, readsBefore + 1);
    expect(service.checkoutCalls, 1);
    expect(find.byKey(const Key('driver_request_pay_button')), findsNothing);
    expect(find.text('Paid'), findsWidgets);
  });

  testWidgets('Paid request has verified label and no payment button', (
    tester,
  ) async {
    final service = _Service()..row = _request('paid');
    await _show(tester, service, (_) async => true);
    expect(find.text('Paid'), findsWidgets);
    final paidChip = tester.widget<Chip>(
      find.byKey(const Key('driver_request_status_28')),
    );
    expect(paidChip.backgroundColor, const Color(0xFFDFF4E6));
    expect(paidChip.labelStyle?.fontWeight, FontWeight.w700);

    expect(find.byKey(const Key('driver_request_payment_paid')), findsNothing);

    expect(find.byKey(const Key('driver_request_pay_button')), findsNothing);
    expect(find.byKey(const Key('driver_request_pay_button')), findsNothing);
    expect(service.checkoutCalls, 0);
  });

  testWidgets('Confirmed zero charge has no payment button', (tester) async {
    final service = _Service()..row = _request('no_charge', charge: '0.00');
    await _show(tester, service, (_) async => true);
    expect(
      find.textContaining('No payment needed for this service'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('driver_request_pay_button')), findsNothing);
  });
}
