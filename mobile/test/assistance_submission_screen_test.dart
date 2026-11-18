import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/screens/driver/assistance_details_screen.dart';
import 'package:roadassist_mobile/screens/driver/assistance_submission_screen.dart';
import 'package:roadassist_mobile/screens/driver/breakdown_location_picker.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/assistance_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

Response<dynamic> _reply(int status, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/'),
  statusCode: status,
  data: data,
);

class _Api extends ApiClient {
  int sessionChecks = 0;
  int eligibilityReads = 0;
  Future<Response<dynamic>> Function()? onEligibility;
  Future<Response<dynamic>> Function()? onSessionCheck;
  _Api() : super(const TokenStorageService());

  final skippedPosts = <Map<String, Object>>[];
  final assistancePosts = <Map<String, Object>>[];
  int requestReads = 0;
  Future<Response<dynamic>> Function(Map<String, Object>)? onSkip;
  Future<Response<dynamic>> Function(Map<String, Object>)? onCreate;
  Future<Response<dynamic>> Function()? onList;

  @override
  Future<Response<dynamic>> postSkippedDiagnostics(Map<String, Object> data) {
    skippedPosts.add(Map<String, Object>.from(data));
    return onSkip!(data);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) {
    expect(path, ApiConfig.serviceRequestsEndpoint);
    final body = Map<String, Object>.from(data! as Map);
    assistancePosts.add(body);
    return onCreate!(body);
  }

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    if (path == ApiConfig.assistanceEligibilityEndpoint) {
      eligibilityReads++;
      return onEligibility?.call() ??
          Future.value(_reply(200, {'eligible': true, 'reason': 'eligible'}));
    }
    if (path == ApiConfig.diagnosticCategoriesEndpoint) {
      sessionChecks++;
      return onSessionCheck?.call() ?? Future.value(_reply(200, <Object>[]));
    }
    expect(path, ApiConfig.serviceRequestsEndpoint);
    requestReads++;
    return onList!();
  }
}

const _details = AssistanceDetailsDraft(
  vehicleId: 17,
  categoryCode: 'starting_battery',
  location: BreakdownLocationSelection(
    latitude: 6.914,
    longitude: 79.965,
    source: BreakdownLocationSource.map,
  ),
  assistanceType: 'assessment',
  problemDescription: 'The vehicle will not start.',
  breakdownAddress: 'Near the bus stop on Main Road',
  driverNotes: 'On the roadside shoulder.',
);

Map<String, Object?> _savedSkip(Map<String, Object> body) => {
  'persistence_confirmed': true,
  'replayed': false,
  'issue_report_id': 91,
  'issue_report': {
    'id': 91,
    'submission_id': body['submission_id'],
    'vehicle': {'id': 17},
    'issue_category': {
      'id': 3,
      'name': 'Starting and battery',
      'description': 'Fictional test category',
    },
    'troubleshooting_status': 'skipped',
    'possible_fault_area': null,
    'diagnostic_snapshot': {
      'troubleshooting_mode': 'skipped',
      'safety_screening_performed': false,
      'answers': null,
      'reported_category_code': 'starting_battery',
      'effective_category_code': 'starting_battery',
      'accepted_references': {
        'selected_category': {
          'id': 3,
          'code': 'starting_battery',
          'name': 'Starting and battery',
        },
        'effective_category': {
          'id': 3,
          'code': 'starting_battery',
          'name': 'Starting and battery',
        },
      },
    },
  },
};

Map<String, Object?> _requestRow({
  required int reportId,
  String status = 'matched',
}) => {
  'id': 28,
  'issue_report': {'id': reportId},
  'vehicle': {'id': 17},
  'status': status,
  'assistance_type': 'assessment',
  'breakdown_latitude': '6.914000',
  'breakdown_longitude': '79.965000',
  'breakdown_address': 'Near the bus stop on Main Road',
};

Response<dynamic> _created({
  required int reportId,
  String status = 'matched',
  int matchCount = 1,
}) => _reply(201, {
  'match_count': matchCount,
  'service_request': _requestRow(reportId: reportId, status: status),
});

Future<void> _mount(
  WidgetTester tester,
  _Api api, {
  int? savedReportId,
  bool Function()? isSessionCurrent,
  void Function()? onLeave,
  void Function()? onOpenMyRequests,
  void Function()? onStartNewReport,
  AssistanceDetailsDraft details = _details,
  double textScale = 1,
  bool visible = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: SingleChildScrollView(
          child: AssistanceSubmissionScreen(
            details: details,
            service: AssistanceService(api),
            isSessionCurrent: isSessionCurrent ?? () => true,
            onLeave: onLeave ?? () {},
            onOpenMyRequests: onOpenMyRequests,
            onStartNewReport: onStartNewReport,
            knownIssueReportId: savedReportId,
            visible: visible,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = find.byKey(Key(id));
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  for (final searched in [true, false]) {
    testWidgets(
      '${searched ? 'Search' : 'GPS'} label and landmark stay separate',
      (tester) async {
        final api = _Api();
        api.onCreate = (_) async => _created(reportId: 73);

        final details = AssistanceDetailsDraft(
          vehicleId: _details.vehicleId,
          categoryCode: _details.categoryCode,
          location: BreakdownLocationSelection(
            latitude: 6.914,
            longitude: 79.965,
            source: searched
                ? BreakdownLocationSource.map
                : BreakdownLocationSource.gps,
            placeLabel: searched ? 'Fixture searched place' : null,
          ),
          assistanceType: 'assessment',
          problemDescription: _details.problemDescription,
          breakdownAddress: 'Near the entrance.',
          driverNotes: _details.driverNotes,
        );

        await _mount(tester, api, savedReportId: 73, details: details);

        expect(
          find.text(
            searched
                ? 'Breakdown location: Fixture searched place'
                : 'Breakdown location: Coordinates: 6.914000, 79.965000',
          ),
          findsOneWidget,
        );
        expect(find.text('Technical location details'), findsNothing);

        await _tap(tester, 'assistance_send_request');

        expect(api.assistancePosts, hasLength(1));
        expect(api.assistancePosts.single['assistance_type'], 'assessment');
        expect(
          api.assistancePosts.single['breakdown_address'],
          'Near the entrance.',
        );
        expect(api.assistancePosts.single['breakdown_latitude'], '6.914000');
        expect(api.assistancePosts.single['breakdown_longitude'], '79.965000');
        if (searched) {
          expect(
            api.assistancePosts.single['breakdown_place_label'],
            'Fixture searched place',
          );
        } else {
          expect(
            api.assistancePosts.single.containsKey('breakdown_place_label'),
            isFalse,
          );
        }
      },
    );
  }

  testWidgets('Confirmed success is compact without a stale provider status', (
    tester,
  ) async {
    final api = _Api();
    api.onCreate = (_) async =>
        _created(reportId: 73, status: 'requested', matchCount: 0);
    await _mount(tester, api, savedReportId: 73, onOpenMyRequests: () {});
    await _tap(tester, 'assistance_send_request');

    expect(find.text('Request sent!'), findsOneWidget);
    expect(find.textContaining('Request #'), findsNothing);
    expect(
      find.text('Saved update: No eligible providers found'),
      findsNothing,
    );
    expect(find.textContaining('none had accepted'), findsNothing);
    expect(
      find.textContaining('Waiting for provider acceptance'),
      findsNothing,
    );
    expect(find.text('Last confirmed status'), findsNothing);
    expect(find.textContaining('Problem:'), findsNothing);
    expect(find.textContaining('Type:'), findsNothing);
    expect(find.textContaining('Breakdown pin:'), findsNothing);
    expect(find.textContaining('Notes:'), findsNothing);
    expect(
      find.byKey(const Key('assistance_created_next_steps')),
      findsNothing,
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(api.assistancePosts, hasLength(1));
    expect(api.assistancePosts.single['issue_report_id'], 73);
    expect(api.requestReads, 0);
  });

  const reconciledStatuses = {
    'requested': 'Waiting for an update',
    'matched': 'Waiting for provider acceptance',
    'accepted': 'Provider accepted',
    'in_progress': 'Assistance in progress',
    'completed': 'Request completed',
    'cancelled': 'Request cancelled',
  };

  for (final entry in reconciledStatuses.entries) {
    testWidgets('Reconciled ${entry.key} is compact without another POST', (
      tester,
    ) async {
      final api = _Api();
      api.onCreate = (_) async =>
          throw const FormatException('Fictional lost response');
      api.onList = () async =>
          _reply(200, [_requestRow(reportId: 73, status: entry.key)]);

      await _mount(tester, api, savedReportId: 73);
      await _tap(tester, 'assistance_send_request');

      expect(find.text('Request sent!'), findsNothing);
      await _tap(tester, 'assistance_check_requests');

      expect(find.text('Request sent!'), findsOneWidget);
      expect(find.textContaining('Request #'), findsNothing);
      expect(
        find.textContaining('Waiting for provider acceptance'),
        findsNothing,
      );
      expect(find.textContaining('none had accepted'), findsNothing);
      expect(find.text('No eligible providers found'), findsNothing);
      expect(find.textContaining('Problem:'), findsNothing);
      expect(api.assistancePosts, hasLength(1));
      expect(api.requestReads, 1);
    });
  }

  testWidgets('Compact actions fit 320 pixels with enlarged text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final api = _Api();
    api.onCreate = (_) async => _created(reportId: 73);
    await _mount(
      tester,
      api,
      savedReportId: 73,
      textScale: 2,
      onOpenMyRequests: () {},
    );
    await _tap(tester, 'assistance_send_request');

    for (final key in [
      'assistance_go_to_my_requests',
      'assistance_leave_submission',
    ]) {
      final action = find.byKey(Key(key));
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      final rect = tester.getRect(action);
      expect(rect.height, greaterThanOrEqualTo(48));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(900));
    }
    expect(tester.takeException(), isNull);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('Confirmed success opens My Requests without another POST', (
    tester,
  ) async {
    final api = _Api();
    var requestOpens = 0;
    var homeReturns = 0;
    api.onCreate = (_) async => _created(reportId: 73);

    await _mount(
      tester,
      api,
      savedReportId: 73,
      onOpenMyRequests: () => requestOpens++,
      onLeave: () => homeReturns++,
    );

    expect(find.byKey(const Key('assistance_go_to_my_requests')), findsNothing);

    await _tap(tester, 'assistance_send_request');
    expect(
      find.byKey(const Key('assistance_go_to_my_requests')),
      findsOneWidget,
    );

    await _tap(tester, 'assistance_go_to_my_requests');

    expect(requestOpens, 1);
    expect(homeReturns, 0);
    expect(api.assistancePosts, hasLength(1));
    expect(api.skippedPosts, isEmpty);
    expect(api.requestReads, 0);

    // This isolated callback spy does not change tabs, so Home can also
    // be checked here without remounting or resetting the coordinator.
    await _tap(tester, 'assistance_leave_submission');
    expect(homeReturns, 1);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('GET-confirmed success enables navigation, not another POST', (
    tester,
  ) async {
    final api = _Api();
    var requestOpens = 0;
    api.onCreate = (_) async =>
        throw const FormatException('Fictional lost response');
    api.onList = () async => _reply(200, [_requestRow(reportId: 73)]);

    await _mount(
      tester,
      api,
      savedReportId: 73,
      onOpenMyRequests: () => requestOpens++,
    );

    await _tap(tester, 'assistance_send_request');

    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('assistance_go_to_my_requests')), findsNothing);
    expect(requestOpens, 0);

    await _tap(tester, 'assistance_check_requests');
    await _tap(tester, 'assistance_go_to_my_requests');

    expect(requestOpens, 1);
    expect(api.requestReads, 1);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('Malformed confirmation does not expose navigation', (
    tester,
  ) async {
    final api = _Api();
    var requestOpens = 0;
    api.onCreate = (_) async => _reply(201, <String, Object?>{});

    await _mount(
      tester,
      api,
      savedReportId: 73,
      onOpenMyRequests: () => requestOpens++,
    );
    await _tap(tester, 'assistance_send_request');

    expect(find.byKey(const Key('assistance_go_to_my_requests')), findsNothing);
    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(requestOpens, 0);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('Stale success-button callback cannot navigate another scope', (
    tester,
  ) async {
    final api = _Api();
    var current = true;
    var requestOpens = 0;
    api.onCreate = (_) async => _created(reportId: 73);

    await _mount(
      tester,
      api,
      savedReportId: 73,
      isSessionCurrent: () => current,
      onOpenMyRequests: () => requestOpens++,
    );
    await _tap(tester, 'assistance_send_request');

    final staleCallback = tester
        .widget<FilledButton>(
          find.byKey(const Key('assistance_go_to_my_requests')),
        )
        .onPressed!;

    current = false;
    staleCallback();
    await tester.pump();

    expect(requestOpens, 0);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('no reports or assistance POSTs before explicit Send', (
    tester,
  ) async {
    final api = _Api();
    var leaves = 0;
    await _mount(tester, api, onLeave: () => leaves++);
    expect(find.byKey(const Key('assistance_send_warning')), findsOneWidget);
    expect(api.skippedPosts, isEmpty);
    expect(api.assistancePosts, isEmpty);
    await _tap(tester, 'assistance_leave_submission');
    expect(leaves, 1);
    expect(api.skippedPosts, isEmpty);
    expect(api.assistancePosts, isEmpty);
  });

  testWidgets('saved-guidance report creates one request without skip POST', (
    tester,
  ) async {
    final api = _Api();
    api.onCreate = (_) async => _created(reportId: 73);
    await _mount(tester, api, savedReportId: 73);
    await _tap(tester, 'assistance_send_request');
    expect(api.skippedPosts, isEmpty);
    expect(api.assistancePosts, hasLength(1));
    expect(api.assistancePosts.single['issue_report_id'], 73);
    expect(find.byKey(const Key('assistance_request_created')), findsOneWidget);
    expect(find.byKey(const Key('assistance_send_request')), findsNothing);
  });

  testWidgets('direct path saves skipped report first, then creates request', (
    tester,
  ) async {
    final api = _Api();
    api.onSkip = (body) async => _reply(201, _savedSkip(body));
    api.onCreate = (_) async => _created(reportId: 91);
    await _mount(tester, api);
    await _tap(tester, 'assistance_send_request');
    expect(api.skippedPosts, hasLength(1));
    expect(api.skippedPosts.single.containsKey('answers'), isFalse);
    expect(api.assistancePosts, hasLength(1));
    expect(api.assistancePosts.single['issue_report_id'], 91);
    expect(find.byKey(const Key('assistance_request_created')), findsOneWidget);
  });

  testWidgets('uncertain request only checks GET, never re-POSTs', (
    tester,
  ) async {
    final api = _Api();
    api.onCreate = (_) async => throw const FormatException('lost response');
    api.onList = () async => _reply(200, [_requestRow(reportId: 73)]);
    await _mount(tester, api, savedReportId: 73);
    await _tap(tester, 'assistance_send_request');
    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('assistance_send_request')), findsNothing);
    expect(api.assistancePosts, hasLength(1));
    await _tap(tester, 'assistance_check_requests');
    expect(api.requestReads, 1);
    expect(api.assistancePosts, hasLength(1));
    expect(find.byKey(const Key('assistance_request_created')), findsOneWidget);
  });

  testWidgets('empty GET does not re-enable Send on uncertain POST', (
    tester,
  ) async {
    final api = _Api();
    api.onCreate = (_) async => throw const FormatException('lost response');
    api.onList = () async => _reply(200, []);
    await _mount(tester, api, savedReportId: 73);
    await _tap(tester, 'assistance_send_request');
    await _tap(tester, 'assistance_check_requests');
    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('assistance_send_request')), findsNothing);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('account change after POST conceals the previous result', (
    tester,
  ) async {
    final api = _Api();
    var current = true;
    api.onCreate = (_) async {
      current = false;
      return _created(reportId: 73);
    };
    await _mount(
      tester,
      api,
      savedReportId: 73,
      isSessionCurrent: () => current,
    );
    await _tap(tester, 'assistance_send_request');
    expect(api.assistancePosts, hasLength(1));
    expect(find.byKey(const Key('assistance_submission_screen')), findsNothing);
    expect(find.byKey(const Key('assistance_request_created')), findsNothing);
  });
  for (final reason in ['eligible', 'active_request', 'payment_required']) {
    testWidgets('Reopening via Home checks backend eligibility: $reason', (
      tester,
    ) async {
      final api = _Api();
      var starts = 0;
      api.onCreate = (_) async => _created(reportId: 73);
      api.onEligibility = () async =>
          _reply(200, {'eligible': reason == 'eligible', 'reason': reason});
      await _mount(
        tester,
        api,
        savedReportId: 73,
        onStartNewReport: () => starts++,
      );
      expect(
        find.byKey(const Key('assistance_start_new_report')),
        findsNothing,
      );
      await _tap(tester, 'assistance_send_request');
      // Home hides the old confirmed receipt; Report a breakdown reopens it.
      await _mount(
        tester,
        api,
        savedReportId: 73,
        onStartNewReport: () => starts++,
        visible: false,
      );
      expect(api.eligibilityReads, 0);
      await _mount(
        tester,
        api,
        savedReportId: 73,
        onStartNewReport: () => starts++,
        visible: true,
      );
      expect(
        find.byKey(const Key('assistance_start_new_report')),
        findsNothing,
      );
      expect(api.eligibilityReads, 1);
      expect(starts, reason == 'eligible' ? 1 : 0);
      expect(api.assistancePosts, hasLength(1));
      expect(api.skippedPosts, isEmpty);
      if (reason != 'eligible') {
        expect(
          find.byKey(const Key('assistance_new_report_message')),
          findsOneWidget,
        );
      }
    });
  }

  testWidgets('Uncertain creation cannot start another report', (tester) async {
    final api = _Api();
    var starts = 0;
    api.onCreate = (_) async => throw const FormatException('Lost response');
    api.onList = () async => _reply(200, <Object>[]);
    await _mount(
      tester,
      api,
      savedReportId: 73,
      onStartNewReport: () => starts++,
    );
    await _tap(tester, 'assistance_send_request');
    await _mount(
      tester,
      api,
      savedReportId: 73,
      onStartNewReport: () => starts++,
      visible: false,
    );
    await _mount(
      tester,
      api,
      savedReportId: 73,
      onStartNewReport: () => starts++,
      visible: true,
    );
    expect(find.byKey(const Key('assistance_start_new_report')), findsNothing);
    expect(api.eligibilityReads, 0);
    expect(starts, 0);
    expect(api.assistancePosts, hasLength(1));
  });

  testWidgets('Old session cannot act on new-report eligibility', (
    tester,
  ) async {
    final api = _Api();
    var current = true;
    var starts = 0;
    api.onCreate = (_) async => _created(reportId: 73);
    api.onEligibility = () async {
      current = false;
      return _reply(200, {'eligible': true, 'reason': 'eligible'});
    };
    await _mount(
      tester,
      api,
      savedReportId: 73,
      isSessionCurrent: () => current,
      onStartNewReport: () => starts++,
    );
    await _tap(tester, 'assistance_send_request');
    await _mount(
      tester,
      api,
      savedReportId: 73,
      isSessionCurrent: () => current,
      onStartNewReport: () => starts++,
      visible: false,
    );
    await _mount(
      tester,
      api,
      savedReportId: 73,
      isSessionCurrent: () => current,
      onStartNewReport: () => starts++,
      visible: true,
    );
    expect(starts, 0);
    expect(api.eligibilityReads, 1);
    expect(api.assistancePosts, hasLength(1));
  });
}
