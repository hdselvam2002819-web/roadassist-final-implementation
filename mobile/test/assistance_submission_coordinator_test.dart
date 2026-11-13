import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/assistance_service.dart';
import 'package:roadassist_mobile/services/assistance_submission_coordinator.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

Response<dynamic> _reply(int status, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/'),
  statusCode: status,
  data: data,
);

class _Api extends ApiClient {
  int sessionChecks = 0;
  Future<Response<dynamic>> Function()? onSessionCheck;
  _Api() : super(const TokenStorageService());

  final skips = <Map<String, Object>>[];
  final requests = <Map<String, Object>>[];
  int reads = 0;
  Future<Response<dynamic>> Function(Map<String, Object> body)? onSkip;
  Future<Response<dynamic>> Function(Map<String, Object> body)? onCreate;
  Future<Response<dynamic>> Function()? onList;

  @override
  Future<Response<dynamic>> postSkippedDiagnostics(Map<String, Object> data) {
    skips.add(Map<String, Object>.from(data));
    return onSkip!(data);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) {
    expect(path, ApiConfig.serviceRequestsEndpoint);
    final body = Map<String, Object>.from(data! as Map);
    requests.add(body);
    return onCreate!(body);
  }

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    if (path == ApiConfig.diagnosticCategoriesEndpoint) {
      sessionChecks++;
      return onSessionCheck?.call() ?? Future.value(_reply(200, <Object>[]));
    }
    expect(path, ApiConfig.serviceRequestsEndpoint);
    reads++;
    return onList!();
  }
}

AssistanceSubmissionPlan _plan({int? reportId, double latitude = 6.914}) =>
    AssistanceSubmissionPlan(
      vehicleId: 17,
      categoryCode: 'starting_battery',
      problemDescription: 'Vehicle will not restart after stopping.',
      latitude: latitude,
      longitude: 79.965,
      assistanceType: 'assessment',
      breakdownAddress: 'Near the bus stop on Main Road',
      driverNotes: 'Parked away from traffic.',
      knownIssueReportId: reportId,
      urgencyLevel: 'high',
    );

Map<String, Object?> _savedSkip(
  Map<String, Object> body, {
  bool replay = false,
}) => {
  'persistence_confirmed': true,
  'replayed': replay,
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

Map<String, Object?> _requestRow({int reportId = 91, int id = 28}) => {
  'id': id,
  'issue_report': {'id': reportId},
  'vehicle': {'id': 17},
  'status': 'matched',
  'assistance_type': 'assessment',
  'breakdown_latitude': '6.914000',
  'breakdown_longitude': '79.965000',
  'breakdown_address': 'Near the bus stop on Main Road',
};

Response<dynamic> _createdResponse({int reportId = 91, int matches = 1}) =>
    _reply(201, {
      'match_count': matches,
      'service_request': _requestRow(reportId: reportId),
    });

AssistanceSubmissionCoordinator _flow(
  _Api api, {
  int? reportId,
  required bool Function() isCurrent,
}) => AssistanceSubmissionCoordinator(
  service: AssistanceService(api),
  plan: _plan(reportId: reportId),
  isSessionCurrent: isCurrent,
);

void main() {
  test(
    'saved guidance report is submitted once, without saving skip',
    () async {
      final api = _Api();
      api.onCreate = (_) async => _createdResponse(reportId: 73);
      final flow = _flow(api, reportId: 73, isCurrent: () => true);

      final outcome = await flow.start();
      expect(outcome.stage, AssistanceSubmissionStage.created);
      expect(outcome.request?.id, 28);
      expect(outcome.matchCount, 1);
      expect(api.skips, isEmpty);
      expect(api.requests, hasLength(1));
      expect(api.requests.single['issue_report_id'], 73);
      await expectLater(flow.start(), throwsStateError);
      expect(api.requests, hasLength(1));
    },
  );

  test('direct path saves skipped report before a single request', () async {
    final api = _Api();
    api.onSkip = (body) async => _reply(201, _savedSkip(body));
    api.onCreate = (_) async => _createdResponse(matches: 0);
    final flow = _flow(api, isCurrent: () => true);

    final outcome = await flow.start();
    expect(outcome.stage, AssistanceSubmissionStage.created);
    expect(outcome.issueReportId, 91);
    expect(outcome.matchCount, 0);
    expect(api.skips, hasLength(1));
    expect(api.skips.single.containsKey('answers'), isFalse);
    expect(api.requests, hasLength(1));
    expect(api.requests.single['issue_report_id'], 91);
    expect(
      api.requests.single['breakdown_address'],
      'Near the bus stop on Main Road',
    );
  });

  test('503 skip save requires explicit recovery of exact same UUID', () async {
    final api = _Api();
    var calls = 0;
    api.onSkip = (body) async {
      calls++;
      return calls == 1
          ? _reply(503, {
              'code': 'saved_report_response_unavailable',
              'persistence_confirmed': true,
              'replayed': false,
              'issue_report_id': 91,
            })
          : _reply(200, _savedSkip(body, replay: true));
    };
    api.onCreate = (_) async => _createdResponse();
    final flow = _flow(api, isCurrent: () => true);

    final first = await flow.start();
    expect(
      first.stage,
      AssistanceSubmissionStage.skippedReportRecoveryRequired,
    );
    expect(first.issueReportId, 91);
    expect(api.requests, isEmpty);
    final second = await flow.recoverSkippedReport();
    expect(second.stage, AssistanceSubmissionStage.created);
    expect(api.skips, hasLength(2));
    expect(api.skips.first, api.skips.last);
    expect(api.requests, hasLength(1));
  });

  test(
    'uncertain skip save retries same draft, never invents safety answers',
    () async {
      final api = _Api();
      var calls = 0;
      api.onSkip = (body) async {
        calls++;
        if (calls == 1) throw const ApiException('Offline');
        return _reply(200, _savedSkip(body, replay: true));
      };
      api.onCreate = (_) async => _createdResponse();
      final flow = _flow(api, isCurrent: () => true);

      expect(
        (await flow.start()).stage,
        AssistanceSubmissionStage.skippedReportUncertain,
      );
      expect(api.requests, isEmpty);
      expect(
        (await flow.recoverSkippedReport()).stage,
        AssistanceSubmissionStage.created,
      );
      expect(api.skips.first, api.skips.last);
      expect(api.skips.last.containsKey('answers'), isFalse);
      expect(api.requests, hasLength(1));
    },
  );

  test('rejected skip save never sends request', () async {
    final api = _Api();
    api.onSkip = (_) async =>
        throw const ApiException('Forbidden', statusCode: 403);
    final flow = _flow(api, isCurrent: () => true);
    expect(
      (await flow.start()).stage,
      AssistanceSubmissionStage.skippedReportRejected,
    );
    expect(api.requests, isEmpty);
    await expectLater(flow.recoverSkippedReport(), throwsStateError);
  });

  test(
    'uncertain assistance POST is GET-reconciled, never POST-retried',
    () async {
      final api = _Api();
      api.onCreate = (_) async => throw const ApiException('Timeout');
      api.onList = () async => _reply(200, [_requestRow(reportId: 73)]);
      final flow = _flow(api, reportId: 73, isCurrent: () => true);

      expect(
        (await flow.start()).stage,
        AssistanceSubmissionStage.requestUncertain,
      );
      expect(api.requests, hasLength(1));
      final result = await flow.checkMyRequests();
      expect(result.stage, AssistanceSubmissionStage.created);
      expect(result.matchCount, isNull);
      expect(api.reads, 1);
      expect(api.requests, hasLength(1));
      await expectLater(flow.start(), throwsStateError);
    },
  );

  test('empty list does not authorize resending an uncertain POST', () async {
    final api = _Api();
    api.onCreate = (_) async => throw const ApiException('Offline');
    api.onList = () async => _reply(200, []);
    final flow = _flow(api, reportId: 73, isCurrent: () => true);

    expect(
      (await flow.start()).stage,
      AssistanceSubmissionStage.requestUncertain,
    );
    expect(
      (await flow.checkMyRequests()).stage,
      AssistanceSubmissionStage.requestUncertain,
    );
    expect(api.requests, hasLength(1));
    expect(api.reads, 1);
  });

  test('session change after skip save prevents any assistance POST', () async {
    final api = _Api();
    var current = true;
    api.onSkip = (body) async {
      current = false;
      return _reply(201, _savedSkip(body));
    };
    final flow = _flow(api, isCurrent: () => current);

    final outcome = await flow.start();
    expect(outcome.stage, AssistanceSubmissionStage.sessionChanged);
    expect(outcome.issueReportId, isNull);
    expect(outcome.request, isNull);
    expect(api.skips, hasLength(1));
    expect(api.requests, isEmpty);
  });

  test('a second start cannot race a pending POST', () async {
    final api = _Api();
    final gate = Completer<Response<dynamic>>();
    api.onCreate = (_) => gate.future;
    final flow = _flow(api, reportId: 73, isCurrent: () => true);

    final pending = flow.start();
    await expectLater(flow.start(), throwsStateError);
    expect(api.requests, hasLength(1));
    gate.complete(_createdResponse(reportId: 73));
    expect((await pending).stage, AssistanceSubmissionStage.created);
    expect(api.requests, hasLength(1));
  });

  test('invalid coordinates are rejected before any POST is possible', () {
    expect(() => _plan(latitude: double.nan), throwsArgumentError);
    expect(() => _plan(latitude: 91), throwsArgumentError);
  });

  test('a forged skip response cannot progress to assistance POST', () async {
    final api = _Api();
    api.onSkip = (body) async {
      final forged = _savedSkip(body);
      final report = Map<String, Object?>.from(
        forged['issue_report']! as Map<String, Object?>,
      );
      report['submission_id'] = 'not-the-submitted-uuid';
      forged['issue_report'] = report;
      return _reply(201, forged);
    };
    final flow = _flow(api, isCurrent: () => true);
    expect(
      (await flow.start()).stage,
      AssistanceSubmissionStage.skippedReportUncertain,
    );
    expect(api.requests, isEmpty);
  });
}
