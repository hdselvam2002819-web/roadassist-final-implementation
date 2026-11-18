import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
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

  final reads = <String>[];
  final posts = <String>[];
  final postBodies = <Object?>[];
  Future<Response<dynamic>> Function(String path)? onGet;
  Future<Response<dynamic>> Function(String path)? onPost;

  @override
  Future<Response<dynamic>> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) {
    reads.add(path);
    return onGet!(path);
  }

  @override
  Future<Response<dynamic>> post(String path, {Object? data}) {
    posts.add(path);
    postBodies.add(data);

    if (!path.endsWith('/retry-matching/')) {
      expect(data, isNull);
    }

    return onPost!(path);
  }
}

Map<String, dynamic> _row({
  int id = 28,
  String status = 'matched',
  bool withProvider = false,
  String? assistanceType = 'assessment',
}) => {
  'id': id,
  'vehicle': {
    'id': 17,
    'registration_number': 'CAR-1717',
    'make': 'Toyota',
    'model': 'Aqua',
  },
  'issue_report': {'id': 91, 'description': 'Vehicle stopped safely.'},
  'issue_category_name': 'Starting and battery',
  'breakdown_latitude': '6.914000',
  'breakdown_longitude': '79.965000',
  'breakdown_address': 'Near the bridge',
  'driver_notes': 'Call on arrival.',
  'urgency_level': 'high',
  'urgency_level_display': 'High',
  'assistance_type': assistanceType,
  'status': status,
  'status_display': status == 'matched' ? 'Matched' : null,
  'payment_eligible': status == 'completed',
  'requested_at': '2026-11-11T01:30:00+05:30',
  'accepted_provider': withProvider
      ? {
          'id': 9,
          'business_name': 'Demo Garage',
          'provider_type_display': 'Garage',
          'city_or_area': 'Test area',
          'contact_number': '0110000000',
        }
      : null,
  'status_history': [
    {
      'id': 1,
      'status': 'requested',
      'status_display': 'Requested',
      'note': 'Driver requested roadside assistance.',
      'created_at': '2026-11-11T01:30:00+05:30',
    },
  ],
};

void main() {
  test(
    'Stored place name is readable through a fresh service instance',
    () async {
      final api = _Api();
      final row = _row()..['breakdown_place_label'] = 'Fixture searched place';
      api.onGet = (_) async => _response(200, row);

      final first = await DriverRequestsService(api).requestDetail(28);
      final reopened = await DriverRequestsService(api).requestDetail(28);

      expect(first.breakdownPlaceLabel, 'Fixture searched place');
      expect(reopened.breakdownLocationLabel, 'Fixture searched place');
      expect(reopened.address, 'Near the bridge');
      expect(reopened.latitude, 6.914);
      expect(reopened.longitude, 79.965);
      expect(api.posts, isEmpty);
    },
  );

  test('Historical recovery and unnamed locations remain readable', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, _row(assistanceType: 'recovery'));

    final request = await DriverRequestsService(api).requestDetail(28);

    expect(request.assistanceType, 'recovery');
    expect(request.assistanceLabel, 'Recovery / towing');
    expect(request.breakdownPlaceLabel, isNull);
    expect(request.breakdownLocationLabel, 'Coordinates: 6.914000, 79.965000');
    expect(api.posts, isEmpty);
  });

  test('History uses only the authenticated driver list endpoint', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, [_row(id: 2), _row(id: 10)]);
    final service = DriverRequestsService(api);
    final result = await service.listRequests();
    expect(api.reads, [ApiConfig.serviceRequestsEndpoint]);
    expect(result.map((row) => row.id), [10, 2]);
    expect(result.first.vehicleLabel, 'Toyota Aqua · CAR-1717');
    expect(result.first.status, 'matched');
    expect(result.first.history, hasLength(1));
  });

  test('Vehicle labels omit missing optional details safely', () async {
    final api = _Api();
    final service = DriverRequestsService(api);

    const cases = [
      {
        'vehicle': {
          'id': 17,
          'make': 'Toyota',
          'model': 'Aqua',
          'registration_number': null,
        },
        'expected': 'Toyota Aqua',
      },
      {
        'vehicle': {
          'id': 17,
          'make': null,
          'model': null,
          'registration_number': 'CAR-1717',
        },
        'expected': 'CAR-1717',
      },
      {
        'vehicle': {
          'id': 17,
          'make': null,
          'model': null,
          'registration_number': null,
        },
        'expected': 'Vehicle #17',
      },
      {
        'vehicle': {
          'id': 17,
          'make': ' ',
          'model': '',
          'registration_number': ' ',
        },
        'expected': 'Vehicle #17',
      },
    ];

    for (final item in cases) {
      final row = _row()..['vehicle'] = item['vehicle'];
      api.onGet = (_) async => _response(200, row);

      final request = await service.requestDetail(28);
      expect(request.vehicleLabel, item['expected']);
      expect(request.vehicleLabel, isNot(contains('null')));
    }

    expect(api.posts, isEmpty);
  });

  test('Empty list is valid and does not imply request creation', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, <Object>[]);
    expect(await DriverRequestsService(api).listRequests(), isEmpty);
    expect(api.posts, isEmpty);
  });

  test('Paginated list is accepted for future backend compatibility', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, {
      'results': [_row()],
    });
    expect(await DriverRequestsService(api).listRequests(), hasLength(1));
  });

  test(
    'Invalid list response fails without presenting partial records',
    () async {
      final api = _Api();
      api.onGet = (_) async => _response(200, [
        _row(),
        {'id': 44},
      ]);
      await expectLater(
        DriverRequestsService(api).listRequests(),
        throwsA(isA<ApiException>()),
      );
    },
  );

  test('Detail GET validates id and required endpoint format', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, _row());
    final service = DriverRequestsService(api);
    expect((await service.requestDetail(28)).id, 28);
    expect(api.reads.single, '/api/service-requests/28/');
    await expectLater(service.requestDetail(29), throwsA(isA<ApiException>()));
    expect(api.posts, isEmpty);
  });

  test('Nonpositive request IDs are rejected without network access', () async {
    final api = _Api();
    final service = DriverRequestsService(api);
    await expectLater(service.requestDetail(0), throwsArgumentError);
    await expectLater(service.cancel(-1), throwsArgumentError);
    await expectLater(service.confirmCompletion(0), throwsArgumentError);
    expect(api.reads, isEmpty);
    expect(api.posts, isEmpty);
  });

  test(
    'Only requested and matched states permit driver cancellation',
    () async {
      final api = _Api();
      api.onGet = (_) async => _response(200, [
        _row(status: 'requested'),
        _row(id: 29, status: 'matched'),
        _row(id: 30, status: 'accepted', withProvider: true),
      ]);
      final result = await DriverRequestsService(api).listRequests();
      expect(result.map((row) => row.canCancel), [false, true, true]);
    },
  );

  test('Provider details are shown only when returned by backend', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, _row());
    final service = DriverRequestsService(api);
    expect((await service.requestDetail(28)).provider, isNull);
    api.onGet = (_) async =>
        _response(200, _row(status: 'accepted', withProvider: true));
    final accepted = await service.requestDetail(28);
    expect(accepted.provider?.name, 'Demo Garage');
    expect(accepted.provider?.phone, '0110000000');
    expect(accepted.canCancel, false);
  });

  test(
    'Completion confirmation requires accepted provider and correct state',
    () async {
      final api = _Api();
      api.onGet = (_) async => _response(
        200,
        _row(status: 'awaiting_driver_confirmation', withProvider: true),
      );
      final pending = await DriverRequestsService(api).requestDetail(28);
      expect(pending.canConfirmCompletion, true);
      api.onGet = (_) async => _response(
        200,
        _row(status: 'awaiting_driver_confirmation', withProvider: false),
      );
      expect(
        (await DriverRequestsService(api).requestDetail(28))
            .canConfirmCompletion,
        false,
      );
    },
  );

  test(
    'Cancellation sends exactly one POST and checks cancelled response',
    () async {
      final api = _Api();
      api.onPost = (_) async =>
          _response(200, {'service_request': _row(status: 'cancelled')});
      final result = await DriverRequestsService(api).cancel(28);
      expect(result.status, 'cancelled');
      expect(api.posts, ['/api/service-requests/28/cancel/']);
    },
  );

  test(
    'Completion sends one POST and exposes payment state without paying',
    () async {
      final api = _Api();
      api.onPost = (_) async => _response(200, {
        'service_request': _row(status: 'completed', withProvider: true),
      });
      final result = await DriverRequestsService(api).confirmCompletion(28);
      expect(result.isCompletedAwaitingPayment, true);
      expect(api.posts, ['/api/service-requests/28/confirm-completion/']);
    },
  );

  test('Mismatched POST response never confirms a driver action', () async {
    final api = _Api();
    api.onPost = (_) async =>
        _response(200, {'service_request': _row(id: 99, status: 'cancelled')});
    await expectLater(
      DriverRequestsService(api).cancel(28),
      throwsA(isA<ApiException>()),
    );
    expect(api.posts, hasLength(1));
  });

  test('Uncertain POST never gets automatically retried by service', () async {
    final api = _Api();
    api.onPost = (_) async => throw const ApiException('Network interrupted.');
    await expectLater(
      DriverRequestsService(api).cancel(28),
      throwsA(isA<ApiException>()),
    );
    expect(api.posts, hasLength(1));
    expect(api.reads, isEmpty);
  });

  test('Legacy null assistance type remains viewable', () async {
    final api = _Api();
    api.onGet = (_) async => _response(200, _row(assistanceType: null));
    final result = await DriverRequestsService(api).requestDetail(28);
    expect(result.assistanceLabel, contains('legacy'));
  });

  test(
    'Invalid coordinates are not displayed as a valid breakdown pin',
    () async {
      final api = _Api();
      final bad = _row()..['breakdown_latitude'] = 'NaN';
      api.onGet = (_) async => _response(200, [bad]);
      await expectLater(
        DriverRequestsService(api).listRequests(),
        throwsA(isA<ApiException>()),
      );
    },
  );

  test(
    'An accepted provider blocks cancellation even with inconsistent status',
    () async {
      final api = _Api();
      api.onGet = (_) async =>
          _response(200, _row(status: 'matched', withProvider: true));

      final result = await DriverRequestsService(api).requestDetail(28);
      expect(result.provider, isNotNull);
      expect(result.canCancel, isFalse);
      expect(api.posts, isEmpty);
    },
  );

  test('Cancellation HTTP 400 is propagated without retry', () async {
    final api = _Api();
    api.onPost = (_) async => throw const ApiException(
      'The request status changed.',
      statusCode: 400,
    );

    await expectLater(
      DriverRequestsService(api).cancel(28),
      throwsA(
        isA<ApiException>().having(
          (error) => error.statusCode,
          'statusCode',
          400,
        ),
      ),
    );

    expect(api.posts, ['/api/service-requests/28/cancel/']);
    expect(api.reads, isEmpty);
  });

  test('Retry sends one revision-bound POST for the same request', () async {
    final api = _Api();

    final row = _row()
      ..['matching'] = {
        'state': 'waiting',
        'pending_count': 1,
        'can_retry': false,
        'revision': 2,
        'retry_after_seconds': 0,
        'reason': 'pending',
      };

    api.onPost = (_) async =>
        _response(200, {'match_count': 1, 'service_request': row});

    final updated = await DriverRequestsService(api)
        .retryMatching(28, expectedRevision: 1);

    expect(updated.id, 28);
    expect(updated.matching!.revision, 2);
    expect(updated.matching!.state, 'waiting');

    expect(api.posts, ['/api/service-requests/28/retry-matching/']);
    expect(api.postBodies, [
      {'expected_revision': 1},
    ]);
  });

  test('Malformed matching metadata never grants retry permission', () {
    expect(
      () => DriverMatchingInfo.fromJson({
        'state': 'waiting',
        'pending_count': 1,
        'can_retry': true,
        'revision': 1,
        'retry_after_seconds': 0,
        'reason': 'ready',
      }),
      throwsA(isA<ApiException>()),
    );
  });

  test('Two-offer limit keeps retry unavailable', () {
    final matching = DriverMatchingInfo.fromJson({
      'state': 'declined',
      'pending_count': 0,
      'can_retry': false,
      'revision': 2,
      'retry_after_seconds': 0,
      'reason': 'offer_limit',
    });

    expect(matching.canRetry, isFalse);
    expect(matching.reason, 'offer_limit');
    expect(matching.message, contains('No suitable providers'));
    expect(matching.message, isNot(contains('two-offer')));
  });
  test('Retry history simplifies internal matching policy only', () {
    const audit =
        'Provider search round 2 started. 0 offer(s) expired; '
        '0 unavailable offer(s) closed. '
        'Each Provider may receive at most two offers for this request.';
    expect(
      driverRequestHistoryNote('requested', audit),
      'You asked RoadAssist to find an available provider again.',
    );
    const correction = 'Final service charge corrected: fictional reason.';
    expect(
      driverRequestHistoryNote('awaiting_driver_confirmation', correction),
      correction,
    );
  });
}
