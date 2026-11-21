import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/driver/my_requests_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/driver_requests_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

DriverRequestInfo _request({
  int id = 28,
  String status = 'matched',
  String? paymentStatus,
  bool accepted = false,
  String vehicleLabel = 'Toyota Aqua · CAR-1717',
  String? vehicleType = 'car',
  String? assistanceType = 'assessment',
  String? breakdownPlaceLabel,
  DateTime? requestedAt,
  bool missingTimestamp = false,
  String? finalServiceCharge,
  int serviceChargeRevision = 0,
  String workSummary = '',
  List<DriverRequestEvent>? history,
  DriverMatchingInfo? matching,
}) => DriverRequestInfo(
  id: id,
  vehicleId: 17,
  reportId: 91,
  vehicleLabel: vehicleLabel,
  vehicleType: vehicleType,
  categoryName: 'Starting and battery',
  issueDescription: 'Vehicle stopped safely.',
  status: status,
  statusLabel: status.replaceAll('_', ' '),
  assistanceType: assistanceType,
  urgency: 'High',
  address: 'Near the bridge',
  breakdownPlaceLabel: breakdownPlaceLabel,
  latitude: 6.914,
  longitude: 79.965,
  driverNotes: 'Please call on arrival.',
  requestedAt: missingTimestamp
      ? null
      : requestedAt ?? DateTime.utc(2026, 11, 11, 1, 30),
  provider: accepted
      ? const DriverRequestProvider(
          name: 'Demo Garage',
          phone: '0110000000',
          area: 'Test area',
          type: 'Garage',
        )
      : null,
  paymentEligible: status == 'completed',
  paymentStatus: paymentStatus,
  finalServiceCharge: finalServiceCharge,
  serviceChargeCurrency: finalServiceCharge == null ? null : 'LKR',
  serviceChargeRevision: serviceChargeRevision,
  workSummary: workSummary,
  matching: matching,
  history:
      history ??
      [
        DriverRequestEvent(
          status: 'requested',
          label: 'Requested',
          note: 'Driver requested roadside assistance.',
          timestamp: DateTime.utc(2026, 11, 11),
        ),
      ],
);

class _Service extends DriverRequestsService {
  _Service() : super(ApiClient(const TokenStorageService()));

  List<DriverRequestInfo> rows = [_request()];
  int listCalls = 0;
  int detailCalls = 0;
  int cancelCalls = 0;
  int completionCalls = 0;
  int retryCalls = 0;
  Future<DriverRequestInfo> Function(int, int)? retryOverride;
  final detailIds = <int>[];
  final cancelIds = <int>[];
  final completionIds = <int>[];
  bool throwOnCancel = false;
  bool throwOnList = false;
  Completer<List<DriverRequestInfo>>? pendingList;
  Completer<DriverRequestInfo>? pendingCancel;
  Completer<DriverRequestInfo>? pendingDetail;
  Future<DriverRequestInfo> Function(int id)? cancelOverride;

  @override
  Future<List<DriverRequestInfo>> listRequests() async {
    listCalls++;
    if (throwOnList) {
      throw const ApiException('Offline.');
    }
    if (pendingList != null) {
      return pendingList!.future;
    }
    return rows;
  }

  @override
  Future<DriverRequestInfo> requestDetail(int id) async {
    detailCalls++;
    detailIds.add(id);
    final pending = pendingDetail;
    if (pending != null) {
      return pending.future;
    }
    return rows.singleWhere((row) => row.id == id);
  }

  @override
  Future<DriverRequestInfo> cancel(int id) async {
    cancelCalls++;
    cancelIds.add(id);
    final override = cancelOverride;
    if (override != null) {
      return override(id);
    }
    if (throwOnCancel) {
      throw const ApiException('Network timeout.');
    }
    final pending = pendingCancel;
    final updated = pending != null
        ? await pending.future
        : _request(id: id, status: 'cancelled');

    rows = [
      for (final row in rows)
        if (row.id == id) updated else row,
    ];
    return updated;
  }

  @override
  Future<DriverRequestInfo> confirmCompletion(
    int id, {
    String? reviewedServiceCharge,
    int? reviewedServiceChargeRevision,
  }) async {
    completionCalls++;
    completionIds.add(id);
    final updated = _request(id: id, status: 'completed', accepted: true);
    rows = [
      for (final row in rows)
        if (row.id == id) updated else row,
    ];
    return updated;
  }

  @override
  Future<DriverRequestInfo> retryMatching(
    int id, {
    required int expectedRevision,
  }) async {
    retryCalls++;

    final handler = retryOverride;
    if (handler == null) {
      throw StateError('Unexpected retry in test.');
    }

    final updated = await handler(id, expectedRevision);
    rows = [
      for (final row in rows)
        if (row.id == id) updated else row,
    ];

    return updated;
  }
}

class _Harness {
  final service = _Service();
  bool current = true;
  int reportClicks = 0;
  int homeBack = 0;
  final busyChanges = <bool>[];

  Future<void> mount(WidgetTester tester, {double textScale = 1, int initialTab = 0}) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: MyRequestsScreen(
              initialTab: initialTab,
              service: service,
              isSessionCurrent: () => current,
              onReportBreakdown: () => reportClicks++,
              onBackToHome: () => homeBack++,
              onActionBusyChanged: busyChanges.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  final target = find.byKey(Key(key));
  expect(target, findsOneWidget);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

// Select the actual UI tab, rather than relying on the legacy all-cards
// layout. A tab click is UI-only and must never dispatch a mutation.
Future<void> _tab(WidgetTester tester, String name) async {
  final tab = find.descendant(
    of: find.byKey(const Key('driver_requests_tab_bar')),
    matching: find.byWidgetPredicate(
      (widget) => widget is Tab && (widget.text ?? '').startsWith('$name ('),
    ),
  );
  expect(tab, findsOneWidget);
  await tester.ensureVisible(tab);
  await tester.tap(tab);
  await tester.pumpAndSettle();
}

DriverMatchingInfo _matching({
  String state = 'no_match',
  bool retry = true,
  int revision = 1,
  int pending = 0,
  int waitSeconds = 0,
  String? reason,
}) => DriverMatchingInfo(
  state: state,
  pendingCount: pending,
  canRetry: retry,
  revision: revision,
  retryAfterSeconds: waitSeconds,
  reason: reason ?? (retry ? 'ready' : 'pending'),
);

Future<void> _phase6PumpUntil(
  WidgetTester tester,
  bool Function() reached,
) async {
  for (var i = 0; i < 30 && !reached(); i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }

  expect(reached(), isTrue, reason: 'Fixture barrier not reached.');
}

void main() {
  testWidgets('Stored place name is primary and coordinates are collapsed', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [_request(breakdownPlaceLabel: 'Fixture searched place')];
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');

    expect(find.text('Fixture searched place'), findsWidgets);
    expect(find.text('Near the bridge'), findsOneWidget);
    expect(find.text('Landmark'), findsOneWidget);
    expect(find.text('6.914000, 79.965000'), findsNothing);
    expect(find.text('Technical location details'), findsNothing);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  for (final status in ['requested', 'matched', 'accepted', 'cancelled']) {
    testWidgets(
      '$status card shows the new hierarchy without changing actions',
      (tester) async {
        final h = _Harness();
        final request = _request(
          status: status,
          accepted: status == 'accepted',
          requestedAt: DateTime(2026, 11, 11, 21, 18),
        );
        h.service.rows = [request];
        await h.mount(tester);
        if (status == 'accepted') await _tab(tester, 'Active');
        if (status == 'cancelled') await _tab(tester, 'Done');

        final card = find.byKey(const Key('driver_request_card_28'));
        final heading = find.byKey(const Key('driver_request_heading_28'));
        final removedReference = find.byKey(
          const Key('driver_request_reference_28'),
        );
        final vehicle = find.byKey(const Key('driver_request_vehicle_28'));
        final vehicleIcon = find.byKey(
          const Key('driver_request_vehicle_icon_28'),
        );
        final date = find.byKey(const Key('driver_request_date_28'));
        final view = find.byKey(const Key('driver_request_open_28'));
        final cancel = find.byKey(const Key('driver_request_cancel_28'));

        expect(tester.widget<Text>(heading).data, 'Roadside assistance');
        expect(removedReference, findsNothing);
        expect(find.textContaining(RegExp(r'Request\s*#\s*\d+')), findsNothing);
        expect(tester.widget<Text>(vehicle).data, 'Toyota Aqua · CAR-1717');
        expect(tester.widget<Text>(date).data, '11 Nov 2026 · 9:18 PM');
        expect(
          find.byKey(const Key('driver_request_location_28')),
          findsOneWidget,
        );

        final badge = find.byKey(const Key('driver_request_status_28'));
        if (status == 'cancelled') {
          final cancelledChip = tester.widget<Chip>(badge);
          expect(cancelledChip.backgroundColor, const Color(0xFFFCE6EA));
          expect(cancelledChip.labelStyle?.fontWeight, FontWeight.w700);
        }
        if (status == 'matched') {
          final pendingChip = tester.widget<Chip>(badge);
          expect(pendingChip.backgroundColor, const Color(0xFFFFE2AA));
          expect(pendingChip.labelStyle?.fontWeight, FontWeight.w700);
        }
        expect(
          find.descendant(
            of: badge,
            matching: find.text(
              request.isCompletedAwaitingPayment
                  ? 'Payment pending'
                  : driverRequestFriendlyStatus(
                      request.status,
                      request.statusLabel,
                    ),
            ),
          ),
          findsOneWidget,
        );
        expect(vehicleIcon, findsOneWidget);
        expect(
          find.descendant(
            of: vehicleIcon,
            matching: find.byIcon(Icons.directions_car_outlined),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: card,
            matching: find.byIcon(Icons.calendar_today_outlined),
          ),
          findsOneWidget,
        );

        expect(
          tester.getTopLeft(heading).dy,
          lessThan(tester.getTopLeft(vehicle).dy),
        );
        expect(
          tester.getTopLeft(vehicle).dy,
          lessThan(tester.getTopLeft(date).dy),
        );
        expect(view, findsOneWidget);

        if (request.canCancel) {
          expect(cancel, findsOneWidget);
          expect(tester.widget<OutlinedButton>(cancel).onPressed, isNotNull);
          expect(
            tester.getRect(cancel).left - tester.getRect(view).right,
            closeTo(18, 0.01),
          );
        } else {
          expect(cancel, findsNothing);
        }

        expect(h.service.listCalls, 1);
        expect(h.service.detailCalls, 0);
        expect(h.service.cancelCalls, 0);
        expect(h.service.completionCalls, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('Driver Home quick links start on Active or Done without POST', (
    tester,
  ) async {
    for (final tab in [1, 2]) {
      final h = _Harness();
      h.service.rows = [
        _request(id: 901, status: 'matched'),
        _request(id: 902, status: 'accepted', accepted: true),
        _request(id: 903, status: 'completed', accepted: true,
            paymentStatus: 'paid'),
      ];
      await h.mount(tester, initialTab: tab);
      expect(find.byKey(Key('driver_request_card_${tab == 1 ? 902 : 903}')),
          findsOneWidget);
      expect(find.byKey(const Key('driver_request_card_901')), findsNothing);
      expect(h.service.cancelCalls, 0);
      expect(h.service.completionCalls, 0);
      expect(h.service.retryCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('New Active Done filters never mix status groups', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(id: 28, status: 'requested'),
      _request(id: 29, status: 'matched'),
      _request(id: 30, status: 'accepted', accepted: true),
      _request(id: 31, status: 'in_progress', accepted: true),
      _request(id: 32, status: 'completed', accepted: true),
      _request(id: 33, status: 'cancelled'),
    ];
    await h.mount(tester);
    expect(find.text('New (2)'), findsOneWidget);
    expect(find.text('Active (2)'), findsOneWidget);
    expect(find.text('Done (2)'), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_29')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_30')), findsNothing);
    await _tab(tester, 'Active');
    expect(find.byKey(const Key('driver_request_card_30')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_31')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_28')), findsNothing);
    await _tab(tester, 'Done');
    expect(find.byKey(const Key('driver_request_card_32')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_33')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_30')), findsNothing);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets('Done sorts payment pending before paid and cancelled, newest first', (
    tester,
  ) async {
    final h = _Harness();
    // The service returns a deliberately mixed list. Payment-pending
    // completed work must be shown before verified paid work, regardless of
    // age; within a payment group use newest-first order. This is display
    // order only: no server mutation and New / Active remain untouched.
    h.service.rows = [
      _request(
        id: 41,
        status: 'cancelled',
        requestedAt: DateTime.utc(2026, 11, 20),
      ),
      _request(
        id: 42,
        status: 'completed',
        accepted: true,
        paymentStatus: 'paid',
        requestedAt: DateTime.utc(2026, 11, 18),
      ),
      _request(
        id: 43,
        status: 'completed',
        accepted: true,
        paymentStatus: 'paid',
        requestedAt: DateTime.utc(2026, 11, 19),
      ),
      _request(
        id: 44,
        status: 'completed',
        accepted: true,
        paymentStatus: 'pending',
        requestedAt: DateTime.utc(2026, 11, 17),
      ),
      _request(
        id: 45,
        status: 'cancelled',
        requestedAt: DateTime.utc(2026, 11, 21),
      ),
    ];
    await h.mount(tester);
    await _tab(tester, 'Done');
    expect(find.text('Done (5)'), findsOneWidget);

    final cards = tester.widgetList<Card>(
      find.byWidgetPredicate(
        (widget) =>
            widget is Card &&
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>)
                .value
                .startsWith('driver_request_card_'),
      ),
    );
    expect(
      [for (final card in cards) (card.key! as ValueKey<String>).value],
      [
        'driver_request_card_44', // Payment pending comes first.
        'driver_request_card_43', // Newest paid request first.
        'driver_request_card_42',
        'driver_request_card_45', // Cancelled requests remain afterward.
        'driver_request_card_41',
      ],
    );
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets('Missing optional card data uses honest fallbacks', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(assistanceType: null, vehicleLabel: '', missingTimestamp: true),
    ];
    await h.mount(tester);

    expect(
      tester
          .widget<Text>(find.byKey(const Key('driver_request_heading_28')))
          .data,
      'Assistance type not recorded',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('driver_request_vehicle_28')))
          .data,
      'Vehicle details not recorded',
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('driver_request_date_28'))).data,
      'Time not available',
    );
    expect(find.textContaining('null'), findsNothing);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets('History loads on entry without sending any POST', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    expect(h.service.listCalls, 1);
    expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);
    expect(find.textContaining('CAR-1717'), findsOneWidget);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
    expect(find.byKey(const Key('driver_requests_refresh')), findsNothing);
  });

  testWidgets('Empty history offers reporting a breakdown', (tester) async {
    final h = _Harness();
    h.service.rows = [];
    await h.mount(tester);
    expect(find.text('No assistance requests yet.'), findsOneWidget);
    await _tap(tester, 'driver_requests_report_breakdown');
    expect(h.reportClicks, 1);
  });

  testWidgets('Details show status history and no unaccepted provider', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');
    expect(h.service.detailCalls, 1);
    expect(h.service.detailIds, [28]);
    expect(find.textContaining(RegExp(r'Request\s*#\s*\d+')), findsNothing);
    expect(find.text('Near the bridge'), findsOneWidget);
    expect(find.text('Coordinates: 6.914000, 79.965000'), findsWidgets);
    expect(find.text('Technical location details'), findsNothing);
    expect(find.byKey(const Key('driver_request_no_provider')), findsOneWidget);
    // The new screen intentionally collapses historical detail until asked.
    await _tap(tester, 'driver_request_history_28');
    expect(find.text('Driver requested roadside assistance.'), findsOneWidget);
    expect(find.byKey(const Key('driver_request_cancel_28')), findsOneWidget);
    expect(
      find.byKey(const Key('driver_request_complete_button')),
      findsNothing,
    );
  });

  testWidgets('Cancellation requires explicit confirmation and a single POST', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');
    await _tap(tester, 'driver_request_cancel_28');
    expect(h.service.cancelCalls, 0);
    await _tap(tester, 'driver_request_keep_button');
    expect(h.service.cancelCalls, 0);
    await _tap(tester, 'driver_request_cancel_28');
    await _tap(tester, 'driver_request_confirm_action');
    expect(h.service.cancelCalls, 1);
    expect(h.service.cancelIds, [28]);
    expect(find.text('Done (1)'), findsOneWidget);
    expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);
    expect(find.textContaining(RegExp(r'Request\s*#\s*\d+')), findsNothing);
    expect(
      find.textContaining('confirmed this request was cancelled'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('driver_request_cancel_28')), findsNothing);
  });

  testWidgets('Completion is available only after provider sign-off', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(status: 'awaiting_driver_confirmation', accepted: true),
    ];
    await h.mount(tester);
    await _tab(tester, 'Active');
    await _tap(tester, 'driver_request_open_28');
    expect(find.text('Demo Garage'), findsOneWidget);
    expect(find.byKey(const Key('driver_request_cancel_28')), findsNothing);
    await _tap(tester, 'driver_request_complete_button');
    expect(h.service.completionCalls, 0);
    await _tap(tester, 'driver_request_confirm_action');
    expect(h.service.completionCalls, 1);
    expect(h.service.completionIds, [28]);
    expect(find.text('Done (1)'), findsOneWidget);
    expect(
      find.byKey(const Key('driver_request_payment_pending')),
      findsOneWidget,
    );
  });

  testWidgets('Uncertain action reconciles by GET and does not resend', (
    tester,
  ) async {
    final h = _Harness();
    h.service.throwOnCancel = true;
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');
    await _tap(tester, 'driver_request_cancel_28');
    await _tap(tester, 'driver_request_confirm_action');
    expect(h.service.cancelCalls, 1);
    expect(h.service.detailCalls, 2); // Initial GET and reconciliation GET.
    final feedback = tester.widget<Text>(
      find.byKey(const Key('driver_request_action_feedback')),
    );
    expect(feedback.data, contains('action could not be confirmed'));
    final cancel = find.byKey(const Key('driver_request_cancel_28'));
    expect(cancel, findsOneWidget);
    expect(tester.widget<OutlinedButton>(cancel).onPressed, isNull);
    expect(
      find.byKey(const Key('driver_request_cancel_locked_28')),
      findsOneWidget,
    );
    await _tap(tester, 'driver_request_refresh_detail');
    expect(h.service.cancelCalls, 1);
    expect(h.service.detailCalls, 3);
  });

  testWidgets('Request history errors offer read-only refresh', (tester) async {
    final h = _Harness();
    h.service.throwOnList = true;
    await h.mount(tester);

    expect(find.byKey(const Key('driver_requests_error')), findsOneWidget);

    h.service.throwOnList = false;
    await _tap(tester, 'driver_requests_refresh');

    expect(h.service.listCalls, 2);
    expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);

    // Refreshing request history must not cancel any request.
    expect(h.service.cancelCalls, 0);
  });

  testWidgets('Android Back closes details before returning Home', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');
    expect(
      find.byKey(const Key('driver_request_detail_panel')),
      findsOneWidget,
    );
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('driver_request_detail_panel')), findsNothing);
    expect(h.homeBack, 0);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(h.homeBack, 1);
    expect(h.service.cancelCalls, 0);
  });

  testWidgets('Android Back is blocked while an action is in flight', (
    tester,
  ) async {
    final h = _Harness();
    final pending = Completer<DriverRequestInfo>();
    h.service.pendingCancel = pending;
    await h.mount(tester);
    await _tap(tester, 'driver_request_open_28');
    await _tap(tester, 'driver_request_cancel_28');
    final confirm = find.byKey(const Key('driver_request_confirm_action'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pump();
    expect(h.service.cancelCalls, 1);
    expect(h.busyChanges, [true]);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pump();
    expect(h.homeBack, 0);
    expect(
      find.byKey(const Key('driver_request_detail_panel')),
      findsOneWidget,
    );
    pending.complete(_request(status: 'cancelled'));
    await tester.pumpAndSettle();
    expect(h.busyChanges, [true, false]);
    expect(h.service.cancelCalls, 1);
  });

  testWidgets('Account scope change prevents late data exposure', (
    tester,
  ) async {
    final h = _Harness();
    final pending = Completer<List<DriverRequestInfo>>();
    h.service.pendingList = pending;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MyRequestsScreen(
            service: h.service,
            isSessionCurrent: () => h.current,
            onReportBreakdown: () => h.reportClicks++,
            onBackToHome: () => h.homeBack++,
            onActionBusyChanged: h.busyChanges.add,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(h.service.listCalls, 1);
    h.current = false;
    pending.complete([_request()]);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('driver_request_card_28')), findsNothing);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets(
    'Requested and matched cards allow cancellation; accepted does not',
    (tester) async {
      final h = _Harness();
      h.service.rows = [
        _request(id: 28, status: 'requested'),
        _request(id: 29, status: 'matched'),
        _request(id: 30, status: 'accepted', accepted: true),
      ];
      await h.mount(tester);

      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('driver_request_cancel_28')),
            )
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('driver_request_cancel_29')),
            )
            .onPressed,
        isNotNull,
      );
      // New contains only requested and matched, not already accepted jobs.
      expect(find.byKey(const Key('driver_request_cancel_30')), findsNothing);
      for (final id in [28, 29]) {
        expect(find.byKey(Key('driver_request_open_$id')), findsOneWidget);
      }
      expect(find.byKey(const Key('driver_request_open_30')), findsNothing);
      await _tab(tester, 'Active');
      expect(find.byKey(const Key('driver_request_open_30')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_cancel_30')), findsNothing);
      await _tab(tester, 'New');

      h.service.rows = [
        _request(id: 28, status: 'accepted', accepted: true),
        _request(id: 29, status: 'matched'),
        _request(id: 30, status: 'accepted', accepted: true),
      ];
      // When a garage accepts a New request, foreground polling moves the
      // Driver to Active so the newly accepted request stays visible.
      // The still-matched request must remain cancellable in New.
      expect(find.byKey(const Key('driver_requests_refresh')), findsNothing);
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();

      expect(find.text('New (1)'), findsOneWidget);
      expect(find.text('Active (2)'), findsOneWidget);
      expect(find.byKey(const Key('driver_request_open_28')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_open_30')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_cancel_28')), findsNothing);
      expect(find.byKey(const Key('driver_request_cancel_29')), findsNothing);

      await _tab(tester, 'New');
      expect(find.byKey(const Key('driver_request_open_28')), findsNothing);
      expect(find.byKey(const Key('driver_request_open_29')), findsOneWidget);
      final matchedCancel = find.byKey(const Key('driver_request_cancel_29'));
      expect(matchedCancel, findsOneWidget);
      expect(tester.widget<OutlinedButton>(matchedCancel).onPressed, isNotNull);

      await _tab(tester, 'Active');
      expect(find.byKey(const Key('driver_request_open_28')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_open_30')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_cancel_28')), findsNothing);
      expect(h.service.cancelCalls, 0);
      expect(h.service.completionCalls, 0);
    },
  );

  testWidgets(
    'HTTP 400 cancellation race refreshes accepted status without resending',
    (tester) async {
      final h = _Harness();
      h.service.cancelOverride = (id) async {
        h.service.rows = [_request(id: id, status: 'accepted', accepted: true)];
        throw const ApiException(
          'The request status changed.',
          statusCode: 400,
        );
      };
      await h.mount(tester);

      await _tap(tester, 'driver_request_cancel_28');
      await _tap(tester, 'driver_request_confirm_action');

      expect(h.service.cancelCalls, 1);
      expect(h.service.detailCalls, 1);
      expect(h.service.listCalls, 2);
      expect(find.text('Active (1)'), findsOneWidget);
      expect(find.byKey(const Key('driver_request_open_28')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_cancel_28')), findsNothing);
      // The feedback is above the status-filtered cards: it cannot disappear
      // when the server moved this request to Active during the race.
      expect(find.textContaining('can no longer be cancelled'), findsOneWidget);
      expect(h.busyChanges, [true, false]);

      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(h.service.cancelCalls, 1);
    },
  );

  testWidgets(
    'Cancelling one card preserves another expanded completion detail',
    (tester) async {
      final h = _Harness();
      h.service.rows = [
        _request(id: 28),
        _request(
          id: 29,
          status: 'awaiting_driver_confirmation',
          accepted: true,
        ),
      ];
      await h.mount(tester);

      await _tab(tester, 'Active');
      await _tap(tester, 'driver_request_open_29');
      expect(find.text('Demo Garage'), findsOneWidget);
      // Changing tabs intentionally collapses the previously expanded card.
      // The other request remains accessible and its data is not overwritten.
      await _tab(tester, 'New');
      await _tap(tester, 'driver_request_cancel_28');
      await _tap(tester, 'driver_request_confirm_action');

      expect(h.service.cancelCalls, 1);
      expect(h.service.completionCalls, 0);
      expect(h.service.rows, hasLength(2));
      expect(
        h.service.rows.singleWhere((row) => row.id == 28).status,
        'cancelled',
      );
      expect(
        h.service.rows.singleWhere((row) => row.id == 29).status,
        'awaiting_driver_confirmation',
      );

      // The just-cancelled request moves to Done, with visible feedback.
      expect(find.text('Done (1)'), findsOneWidget);
      expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);
      expect(
        find.byKey(const Key('driver_request_action_feedback')),
        findsOneWidget,
      );

      // Active request 29 is unchanged and can still be reopened for
      // completion. No unrelated completion or cancellation was sent.
      await _tab(tester, 'Active');
      final otherCard = find.byKey(const Key('driver_request_card_29'));
      expect(otherCard, findsOneWidget);
      await _tap(tester, 'driver_request_open_29');
      expect(
        find.descendant(
          of: otherCard,
          matching: find.byKey(const Key('driver_request_detail_panel')),
        ),
        findsOneWidget,
      );
      expect(find.text('Demo Garage'), findsOneWidget);
      expect(
        find.byKey(const Key('driver_request_complete_button')),
        findsOneWidget,
      );
    },
  );

  testWidgets('Closing pending details releases the detail loading flag', (
    tester,
  ) async {
    final h = _Harness();
    final pending = Completer<DriverRequestInfo>();
    addTearDown(() {
      if (!pending.isCompleted) {
        pending.complete(_request());
      }
    });
    h.service.pendingDetail = pending;
    await h.mount(tester);

    final open = find.byKey(const Key('driver_request_open_28'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pump();
    expect(h.service.detailCalls, 1);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pump();

    h.service.pendingDetail = null;
    pending.complete(_request());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('driver_request_detail_panel')), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const Key('driver_request_cancel_28')),
          )
          .onPressed,
      isNotNull,
    );

    await _tap(tester, 'driver_request_open_28');
    expect(h.service.detailCalls, 2);
    expect(
      find.byKey(const Key('driver_request_detail_panel')),
      findsOneWidget,
    );
  });

  testWidgets(
    'Old cancellation completion cannot affect a newly mounted account',
    (tester) async {
      final a = _Harness();
      final pending = Completer<DriverRequestInfo>();
      addTearDown(() {
        if (!pending.isCompleted) {
          pending.complete(_request(status: 'cancelled'));
        }
      });
      a.service.pendingCancel = pending;
      await a.mount(tester);

      await _tap(tester, 'driver_request_cancel_28');

      final confirm = find.byKey(const Key('driver_request_confirm_action'));
      await tester.ensureVisible(confirm);
      await tester.tap(confirm);
      await tester.pump();

      expect(a.service.cancelCalls, 1);
      expect(a.busyChanges, [true]);

      a.current = false;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      final b = _Harness();
      b.service.rows = [_request(id: 99, status: 'requested')];
      await b.mount(tester);

      pending.complete(_request(status: 'cancelled'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('driver_request_card_99')), findsOneWidget);
      expect(find.byKey(const Key('driver_request_card_28')), findsNothing);
      expect(
        find.byKey(const Key('driver_request_action_feedback')),
        findsNothing,
      );
      expect(a.service.listCalls, 1);
      expect(a.service.detailCalls, 0);
      expect(b.service.cancelCalls, 0);
      expect(b.busyChanges, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Disposal removes an outstanding cancellation dialog without a POST',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      await _tap(tester, 'driver_request_cancel_28');

      expect(
        find.byKey(const Key('driver_request_cancel_dialog')),
        findsOneWidget,
      );

      h.current = false;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      expect(h.service.cancelCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Cancellation controls and dialog fit 320 pixels with enlarged text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final h = _Harness();
      h.service.rows = [
        _request(
          vehicleLabel: 'Toyota Corolla Touring Sports · RA-TEST-1106-01',
        ),
      ];
      await h.mount(tester, textScale: 2);

      expect(
        find.byKey(const Key('driver_request_reference_28')),
        findsNothing,
      );
      expect(find.textContaining(RegExp(r'Request\s*#\s*\d+')), findsNothing);

      for (final key in [
        'driver_request_heading_28',
        'driver_request_status_28',
        'driver_request_vehicle_28',
        'driver_request_date_28',
      ]) {
        final content = find.byKey(Key(key));
        expect(content, findsOneWidget);
        final rect = tester.getRect(content);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(320));
      }
      expect(tester.takeException(), isNull);

      for (final key in [
        'driver_request_open_28',
        'driver_request_cancel_28',
      ]) {
        final control = find.byKey(Key(key));
        await tester.ensureVisible(control);
        await tester.pump();
        final rect = tester.getRect(control);
        expect(rect.height, greaterThanOrEqualTo(48));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(320));
      }
      expect(tester.takeException(), isNull);

      await _tap(tester, 'driver_request_cancel_28');
      expect(tester.takeException(), isNull);
      await _tap(tester, 'driver_request_keep_button');
      expect(h.service.cancelCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('Foreground requests refresh without a manual tap or mutation', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [_request(status: 'matched')];
    await h.mount(tester);
    expect(h.service.listCalls, 1);
    expect(find.text('New (1)'), findsOneWidget);

    // A garage has accepted the offer on another device.
    h.service.rows = [_request(status: 'accepted', accepted: true)];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(h.service.listCalls, greaterThanOrEqualTo(2));
    expect(find.text('Active (1)'), findsOneWidget);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
    await tester.tap(find.text('Active (1)'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('driver_request_card_28')), findsOneWidget);
  });
  testWidgets('History is left aligned and hides technical charge revision', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(
        status: 'awaiting_driver_confirmation',
        accepted: true,
        finalServiceCharge: '2500.00',
        serviceChargeRevision: 1,
        workSummary: 'Changed the battery',
        history: [
          DriverRequestEvent(
            status: 'requested',
            label: 'Requested',
            note: 'The Driver requested roadside assistance.',
            timestamp: DateTime.utc(2026, 11, 17, 6, 40),
          ),
          DriverRequestEvent(
            status: 'in_progress',
            label: 'Work in progress',
            note: 'The garage started the work.',
            timestamp: DateTime.utc(2026, 11, 17, 7, 0),
          ),
        ],
      ),
    ];
    await h.mount(tester);
    await _tab(tester, 'Active');
    await _tap(tester, 'driver_request_open_28');

    expect(find.text('LKR 2500.00'), findsOneWidget);
    expect(find.textContaining('Charge revision 1'), findsNothing);
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('driver_request_charge_revision_28')),
          )
          .data,
      contains('contact the garage'),
    );

    await _tap(tester, 'driver_request_history_28');
    final requested = find.textContaining('Requested ·');
    final inProgress = find.textContaining('Work in progress ·');
    expect(requested, findsOneWidget);
    expect(inProgress, findsOneWidget);
    expect(
      tester.getTopLeft(requested).dx,
      closeTo(tester.getTopLeft(inProgress).dx, 0.5),
    );

    await _tap(tester, 'driver_request_complete_button');
    expect(find.textContaining('(revision 1)'), findsNothing);
    expect(find.textContaining('LKR 2500.00'), findsNWidgets(2));
    expect(h.service.completionCalls, 0);
  });

  testWidgets('Unpaid confirmed service is visibly payment pending', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(
        status: 'completed',
        accepted: true,
        finalServiceCharge: '2500.00',
        serviceChargeRevision: 1,
        workSummary: 'Changed the battery',
      ),
    ];
    await h.mount(tester);
    await _tab(tester, 'Done');

    final badge = find.byKey(const Key('driver_request_status_28'));
    expect(
      find.descendant(of: badge, matching: find.text('Payment pending')),
      findsOneWidget,
    );
    final pendingChip = tester.widget<Chip>(badge);
    expect(pendingChip.backgroundColor, const Color(0xFFFFF1D9));
    expect(pendingChip.labelStyle?.fontWeight, FontWeight.w700);
    await _tap(tester, 'driver_request_open_28');
    expect(
      find.byKey(const Key('driver_request_payment_pending')),
      findsOneWidget,
    );
    expect(find.text('Payment pending'), findsNWidgets(2));
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets('Charge correction reason is an indented history sub-point', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [
      _request(
        status: 'completed',
        accepted: true,
        finalServiceCharge: '2000.00',
        serviceChargeRevision: 3,
        workSummary: 'Changed the battery',
        history: [
          DriverRequestEvent(
            status: 'awaiting_driver_confirmation',
            label: 'Confirm completed work',
            note:
                'Final service charge corrected: LKR 3000.00 to '
                'LKR 2000.00. Charge revision 3. Reason: Revised parts price',
            timestamp: DateTime.utc(2026, 11, 17, 10, 30),
          ),
          DriverRequestEvent(
            status: 'completed',
            label: 'Completed',
            note: 'Driver confirmed completion of the roadside service.',
            timestamp: DateTime.utc(2026, 11, 17, 11, 0),
          ),
        ],
      ),
    ];
    await h.mount(tester);
    await _tab(tester, 'Done');
    await _tap(tester, 'driver_request_open_28');
    await _tap(tester, 'driver_request_history_28');

    final summary = find.text(
      'Final service charge corrected: LKR 3000.00 to '
      'LKR 2000.00. Charge revision 3.',
    );
    final reason = find.text('Reason: Revised parts price');
    expect(summary, findsOneWidget);
    expect(reason, findsOneWidget);
    expect(find.textContaining('Service confirmed ·'), findsOneWidget);
    expect(
      tester.getTopLeft(reason).dx,
      greaterThan(tester.getTopLeft(summary).dx),
    );
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
  });

  testWidgets('Waiting, cooldown and capped searches hide retry', (
    tester,
  ) async {
    for (final matching in [
      _matching(state: 'waiting', retry: false, pending: 1),
      _matching(
        state: 'expired',
        retry: false,
        waitSeconds: 35,
        reason: 'cooldown',
      ),
      _matching(state: 'declined', retry: false, reason: 'offer_limit'),
    ]) {
      final h = _Harness();
      h.service.rows = [_request(matching: matching)];

      await h.mount(tester);

      expect(find.byKey(const Key('driver_request_retry_28')), findsNothing);
      expect(h.service.retryCalls, 0);

      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('Retry single-flight updates only its own request', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [_request(matching: _matching()), _request(id: 29)];

    final gate = Completer<DriverRequestInfo>();

    addTearDown(() {
      if (!gate.isCompleted) {
        gate.complete(_request(matching: _matching(revision: 2)));
      }
    });

    h.service.retryOverride = (id, revision) {
      expect(id, 28);
      expect(revision, 1);
      return gate.future;
    };

    await h.mount(tester);

    final button = find.byKey(const Key('driver_request_retry_28'));
    await tester.ensureVisible(button);
    await tester.tap(button);

    await _phase6PumpUntil(tester, () => h.service.retryCalls == 1);

    // Another tap cannot dispatch a second request.
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    expect(h.service.retryCalls, 1);

    gate.complete(
      _request(
        matching: _matching(
          state: 'waiting',
          retry: false,
          revision: 2,
          pending: 1,
        ),
      ),
    );

    await tester.pumpAndSettle();

    expect(h.service.retryCalls, 1);
    expect(find.byKey(const Key('driver_matching_heading_28')), findsOneWidget);
    expect(find.byKey(const Key('driver_request_retry_28')), findsNothing);
    expect(h.service.rows.singleWhere((r) => r.id == 29).matching, isNull);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Changed server state prevents retry POST', (tester) async {
    final h = _Harness();
    h.service.rows = [_request(matching: _matching())];

    await h.mount(tester);

    // The UI still has the original card, but Django now reports
    // that a provider has already accepted.
    h.service.rows = [_request(status: 'accepted', accepted: true)];

    await _tap(tester, 'driver_request_retry_28');

    expect(h.service.detailCalls, 1);
    expect(h.service.retryCalls, 0);
    expect(h.service.cancelCalls, 0);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Uncertain retry uses GET without repeated POST', (tester) async {
    final h = _Harness();
    h.service.rows = [_request(matching: _matching())];

    h.service.retryOverride = (_, _) async {
      throw const ApiException('Fictional timeout');
    };

    await h.mount(tester);
    await _tap(tester, 'driver_request_retry_28');

    expect(h.service.retryCalls, 1);
    expect(h.service.detailCalls, 2);

    final button = tester.widget<FilledButton>(
      find.byKey(const Key('driver_request_retry_28')),
    );

    expect(button.onPressed, isNull);
    expect(find.textContaining('outcome is uncertain'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Account replacement drops a late retry result', (tester) async {
    final old = _Harness();
    old.service.rows = [_request(matching: _matching())];

    final gate = Completer<DriverRequestInfo>();

    addTearDown(() {
      if (!gate.isCompleted) {
        gate.complete(_request(matching: _matching(revision: 2)));
      }
    });

    old.service.retryOverride = (_, _) => gate.future;
    await old.mount(tester);

    final button = find.byKey(const Key('driver_request_retry_28'));
    await tester.ensureVisible(button);
    await tester.tap(button);

    await _phase6PumpUntil(tester, () => old.service.retryCalls == 1);

    old.current = false;
    await tester.pumpWidget(const SizedBox.shrink());

    final newer = _Harness();
    newer.service.rows = [_request(id: 99)];
    await newer.mount(tester);

    gate.complete(_request(matching: _matching(revision: 2)));

    await tester.pumpAndSettle();

    expect(find.byKey(const Key('driver_request_card_28')), findsNothing);
    expect(find.byKey(const Key('driver_request_card_99')), findsOneWidget);
    expect(newer.service.retryCalls, 0);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Retry panel supports narrow screens and large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final h = _Harness();
    h.service.rows = [_request(matching: _matching(state: 'declined'))];

    await h.mount(tester, textScale: 2);

    expect(find.byKey(const Key('driver_request_retry_28')), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('driver_request_retry_28')),
    );

    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('Latest status does not retain an outdated waiting claim', (
    tester,
  ) async {
    final h = _Harness();
    h.service.rows = [_request(matching: _matching())];
    h.service.retryOverride = (_, _) async => _request(
      matching: _matching(
        state: 'waiting',
        retry: false,
        revision: 2,
        pending: 1,
      ),
    );
    await h.mount(tester);
    await _tap(tester, 'driver_request_retry_28');
    expect(h.service.retryCalls, 1);

    h.service.rows = [
      _request(
        status: 'requested',
        matching: _matching(
          state: 'declined',
          retry: false,
          revision: 2,
          reason: 'offer_limit',
        ),
      ),
    ];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(
      find.text('No suitable providers available right now'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Waiting for a provider response'),
      findsNothing,
    );
    expect(h.service.retryCalls, 1);
    expect(h.service.cancelCalls, 0);
    expect(h.service.completionCalls, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
