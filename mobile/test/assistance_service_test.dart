import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/assistance_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

Response<dynamic> _reply(int code, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/'),
  statusCode: code,
  data: data,
);

class _FakeApiClient extends ApiClient {
  int sessionChecks = 0;
  Future<Response<dynamic>> Function()? onSessionCheck;
  _FakeApiClient() : super(const TokenStorageService());

  final skipCalls = <Map<String, Object>>[];
  final createCalls = <Map<String, Object>>[];
  int requestReads = 0;
  Future<Response<dynamic>> Function(Map<String, Object>)? onSkip;
  Future<Response<dynamic>> Function(Map<String, Object>)? onCreate;
  Future<Response<dynamic>> Function()? onList;
  int eligibilityReads = 0;
  Future<Response<dynamic>> Function()? onEligibility;

  @override
  Future<Response<dynamic>> postSkippedDiagnostics(Map<String, Object> data) {
    skipCalls.add(Map<String, Object>.from(data));
    return onSkip!(data);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) {
    expect(path, ApiConfig.serviceRequestsEndpoint);
    final body = Map<String, Object>.from(data! as Map);
    createCalls.add(body);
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
    if (path == ApiConfig.assistanceEligibilityEndpoint) {
      eligibilityReads++;
      expect(queryParameters, isNull);
      return onEligibility!.call();
    }
    expect(path, ApiConfig.serviceRequestsEndpoint);
    requestReads++;
    return onList!();
  }
}

SkippedReportDraft _skipDraft() => SkippedReportDraft(
  vehicleId: 17,
  categoryCode: 'starting_battery',
  description: 'The vehicle stopped and needs assistance.',
);

Map<String, Object?> _skipSuccess(
  SkippedReportDraft draft, {
  bool replayed = false,
  String? submissionOverride,
}) => {
  'persistence_confirmed': true,
  'replayed': replayed,
  'issue_report_id': 91,
  'issue_report': {
    'id': 91,
    'submission_id': submissionOverride ?? draft.submissionId,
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

AssistanceRequestAttempt _requestAttempt() => AssistanceRequestAttempt(
  issueReportId: 91,
  vehicleId: 17,
  latitude: 6.914,
  longitude: 79.965,
  assistanceType: 'assessment',
  breakdownAddress: 'Driver-confirmed location',
  driverNotes: 'Stopped safely; battery could not start.',
  urgencyLevel: 'high',
);

Map<String, Object?> _requestRow({int reportId = 91}) => {
  'id': 28,
  'issue_report': {'id': reportId},
  'vehicle': {'id': 17},
  'status': 'matched',
  'assistance_type': 'assessment',
  'breakdown_latitude': '6.914000',
  'breakdown_longitude': '79.965000',
  'breakdown_address': 'Driver-confirmed location',
};

void main() {
  for (final (eligible, reason, expected) in [
    (true, 'eligible', AssistanceEligibility.eligible),
    (false, 'active_request', AssistanceEligibility.activeRequest),
    (false, 'payment_required', AssistanceEligibility.paymentRequired),
  ]) {
    test('eligibility GET parses $reason without mutations', () async {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      api.onEligibility = () async =>
          _reply(200, {'eligible': eligible, 'reason': reason});

      expect(await service.checkEligibility(), expected);
      expect(api.eligibilityReads, 1);
      expect(api.sessionChecks, 0);
      expect(api.requestReads, 0);
      expect(api.skipCalls, isEmpty);
      expect(api.createCalls, isEmpty);
    });
  }

  test('malformed eligibility never grants permission', () async {
    final invalidBodies = <Object?>[
      null,
      <Object>[],
      'eligible',
      <String, Object?>{},
      {'eligible': true},
      {'reason': 'eligible'},
      {'eligible': 'true', 'reason': 'eligible'},
      {'eligible': 1, 'reason': 'eligible'},
      {'eligible': true, 'reason': 'active_request'},
      {'eligible': true, 'reason': 'payment_required'},
      {'eligible': false, 'reason': 'eligible'},
      {'eligible': false, 'reason': 'unknown'},
    ];

    for (var index = 0; index < invalidBodies.length; index++) {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      api.onEligibility = () async => _reply(200, invalidBodies[index]);

      await expectLater(
        service.checkEligibility(),
        throwsA(isA<ApiException>()),
        reason: 'Invalid eligibility body $index must fail closed.',
      );
      expect(api.eligibilityReads, 1);
      expect(api.skipCalls, isEmpty);
      expect(api.createCalls, isEmpty);
    }
  });

  test(
    'eligibility preserves unsuccessful HTTP status without retry',
    () async {
      for (final status in [401, 403, 429, 503]) {
        final api = _FakeApiClient();
        final service = AssistanceService(api);
        api.onEligibility = () async =>
            _reply(status, {'eligible': true, 'reason': 'eligible'});

        await expectLater(
          service.checkEligibility(),
          throwsA(
            isA<ApiException>().having(
              (error) => error.statusCode,
              'statusCode',
              status,
            ),
          ),
        );
        expect(api.eligibilityReads, 1);
        expect(api.skipCalls, isEmpty);
        expect(api.createCalls, isEmpty);
      }
    },
  );

  test('eligibility propagates safe API failures without mutations', () async {
    for (final failure in [
      const ApiException('Fixture authentication failure.', statusCode: 401),
      const ApiException('Fixture authorization failure.', statusCode: 403),
      const ApiException('Fixture network failure.'),
    ]) {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      api.onEligibility = () async => throw failure;

      await expectLater(service.checkEligibility(), throwsA(same(failure)));
      expect(api.eligibilityReads, 1);
      expect(api.skipCalls, isEmpty);
      expect(api.createCalls, isEmpty);
    }
  });

  test('skip is saved only with a verified matching report', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final draft = _skipDraft();
    api.onSkip = (_) async => _reply(201, _skipSuccess(draft));

    final result = await service.saveSkippedReport(draft);
    expect(result.state, SkipSaveState.saved);
    expect(result.report?.id, 91);
    expect(result.report?.replayed, false);
    expect(api.skipCalls, hasLength(1));
    expect(api.skipCalls.single['submission_id'], draft.submissionId);
    expect(api.skipCalls.single.containsKey('answers'), isFalse);
    expect(api.createCalls, isEmpty);
  });

  test(
    '503 confirmed save is recovered with same UUID and same body',
    () async {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      final draft = _skipDraft();
      var call = 0;
      api.onSkip = (_) async {
        call++;
        return call == 1
            ? _reply(503, {
                'code': 'saved_report_response_unavailable',
                'persistence_confirmed': true,
                'replayed': false,
                'issue_report_id': 91,
              })
            : _reply(200, _skipSuccess(draft, replayed: true));
      };

      final first = await service.saveSkippedReport(draft);
      expect(first.state, SkipSaveState.confirmedNeedsRecovery);
      expect(first.confirmedReportId, 91);
      expect(first.report, isNull);
      final second = await service.saveSkippedReport(draft);
      expect(second.state, SkipSaveState.saved);
      expect(second.report?.replayed, true);
      expect(api.skipCalls, hasLength(2));
      expect(api.skipCalls[0], api.skipCalls[1]);
    },
  );

  test(
    'skip network ambiguity allows only immutable same-draft replay',
    () async {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      final draft = _skipDraft();
      var call = 0;
      api.onSkip = (_) async {
        call++;
        if (call == 1) throw const ApiException('Connection interrupted.');
        return _reply(200, _skipSuccess(draft, replayed: true));
      };
      expect(
        (await service.saveSkippedReport(draft)).state,
        SkipSaveState.uncertain,
      );
      expect(
        (await service.saveSkippedReport(draft)).state,
        SkipSaveState.saved,
      );
      expect(api.skipCalls[0], api.skipCalls[1]);
    },
  );

  test('forged or mismatched skip response never confirms saved', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final draft = _skipDraft();
    api.onSkip = (_) async => _reply(
      201,
      _skipSuccess(draft, submissionOverride: 'another-account-uuid'),
    );
    expect(
      (await service.saveSkippedReport(draft)).state,
      SkipSaveState.uncertain,
    );
  });

  test('skip report cannot be submitted concurrently', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final draft = _skipDraft();
    final gate = Completer<Response<dynamic>>();
    api.onSkip = (_) => gate.future;
    final pending = service.saveSkippedReport(draft);
    await expectLater(service.saveSkippedReport(draft), throwsStateError);
    gate.complete(_reply(201, _skipSuccess(draft)));
    expect((await pending).state, SkipSaveState.saved);
    expect(api.skipCalls, hasLength(1));
  });

  test(
    'confirmed assistance POST is one-shot and records matching count',
    () async {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      final attempt = _requestAttempt();
      api.onCreate = (_) async => _reply(201, {
        'message': 'Requested.',
        'match_count': 2,
        'service_request': _requestRow(),
      });

      final outcome = await service.createAssistance(attempt);
      expect(outcome.state, AssistanceSendState.created);
      expect(outcome.request?.id, 28);
      expect(outcome.matchCount, 2);
      expect(attempt.hasBeenSent, isTrue);
      expect(api.createCalls.single['breakdown_latitude'], '6.914000');
      expect(api.createCalls.single['breakdown_longitude'], '79.965000');
      expect(api.createCalls.single.containsKey('submission_id'), isFalse);
      await expectLater(service.createAssistance(attempt), throwsStateError);
      expect(api.createCalls, hasLength(1));
    },
  );

  test('unconfirmed POST must reconcile through GET without retry', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final attempt = _requestAttempt();
    api.onCreate = (_) async => throw const ApiException('Timed out.');
    api.onList = () async => _reply(200, [_requestRow()]);

    final outcome = await service.createAssistance(attempt);
    expect(outcome.state, AssistanceSendState.uncertain);
    final recovered = await service.findCreatedAssistance(attempt);
    expect(recovered?.id, 28);
    expect(api.requestReads, 1);
    expect(api.createCalls, hasLength(1));
    await expectLater(service.createAssistance(attempt), throwsStateError);
    expect(api.createCalls, hasLength(1));
  });

  test('empty reconciliation is not permission to post again', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final attempt = _requestAttempt();
    api.onCreate = (_) async => throw const ApiException('Disconnected.');
    api.onList = () async => _reply(200, <Object>[]);
    expect(
      (await service.createAssistance(attempt)).state,
      AssistanceSendState.uncertain,
    );
    expect(await service.findCreatedAssistance(attempt), isNull);
    await expectLater(service.createAssistance(attempt), throwsStateError);
    expect(api.createCalls, hasLength(1));
  });

  test('invalid assistance response never claims creation', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final attempt = _requestAttempt();
    api.onCreate = (_) async => _reply(201, {
      'match_count': 1,
      'service_request': _requestRow(reportId: 999),
    });
    expect(
      (await service.createAssistance(attempt)).state,
      AssistanceSendState.uncertain,
    );
  });

  test('server rejection never automatically resends request', () async {
    final api = _FakeApiClient();
    final service = AssistanceService(api);
    final attempt = _requestAttempt();
    api.onCreate = (_) async => throw const ApiException(
      'An active request already exists.',
      statusCode: 400,
    );
    expect(
      (await service.createAssistance(attempt)).state,
      AssistanceSendState.rejected,
    );
    await expectLater(service.createAssistance(attempt), throwsStateError);
  });

  test(
    'list validates responses before exposing request information',
    () async {
      final api = _FakeApiClient();
      final service = AssistanceService(api);
      api.onList = () async => _reply(200, {
        'results': [_requestRow()],
      });
      final requests = await service.listDriverRequests();
      expect(requests, hasLength(1));
      expect(requests.single.issueReportId, 91);
      expect(requests.single.status, 'matched');

      api.onList = () async => _reply(200, [
        {
          'id': 28,
          'issue_report': {'id': 91},
        },
      ]);
      await expectLater(
        service.listDriverRequests(),
        throwsA(isA<ApiException>()),
      );
    },
  );

  test('invalid coordinates are rejected before any POST', () {
    expect(
      () => AssistanceRequestAttempt(
        issueReportId: 91,
        vehicleId: 17,
        latitude: double.nan,
        longitude: 79.96,
        assistanceType: 'assessment',
        breakdownAddress: '',
        driverNotes: '',
      ),
      throwsArgumentError,
    );
    expect(
      () => AssistanceRequestAttempt(
        issueReportId: 91,
        vehicleId: 17,
        latitude: 6.91,
        longitude: 180.1,
        assistanceType: 'recovery',
        breakdownAddress: '',
        driverNotes: '',
      ),
      throwsArgumentError,
    );
  });
}
