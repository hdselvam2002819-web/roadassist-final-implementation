import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/main.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/assistance_service.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';
import 'package:roadassist_mobile/services/driver_requests_service.dart';
import 'package:roadassist_mobile/screens/driver/driver_assistance_flow.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/auth_service.dart';
import 'package:roadassist_mobile/services/diagnostic_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/services/vehicle_service.dart';
import 'package:roadassist_mobile/state/session_controller.dart';

const _entry = 'driver_report_breakdown_button';
const _submit = 'diagnostic_submit';
const _retry = 'diagnostic_retry_submission';
const _category = 'starting_battery';
const _notice =
    'Stay somewhere safe. Use only observations from this incident.';
const _emergencyAction = 'Do not drive or test the brakes.';
const _createdId = 91;

const _choices = [
  {'value': 'yes', 'label': 'Yes'},
  {'value': 'no', 'label': 'No'},
  {'value': 'unsure', 'label': 'Not sure'},
];

const _uuidV4 =
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-'
    r'[89ab][0-9a-f]{3}-[0-9a-f]{12}$';

Finder _key(String value) => find.byKey(Key(value));

class _MemoryStorage extends TokenStorageService {
  String? _access;
  String? _refresh;
  bool _suppressed = false;

  @override
  Future<String?> readAccessToken() async => _access;

  @override
  Future<String?> readRefreshToken() async => _refresh;

  @override
  Future<bool> readRestorationSuppressed() async => _suppressed;

  @override
  Future<void> writeRestorationSuppressed(bool suppressed) async {
    _suppressed = suppressed;
  }

  @override
  Future<void> saveAccessToken(String accessToken) async {
    _access = accessToken;
  }

  @override
  Future<void> saveRefreshToken(String refreshToken) async {
    _refresh = refreshToken;
  }

  @override
  Future<void> clearTokens() async {
    _access = null;
    _refresh = null;
  }
}

ResponseBody _json(int status, Object? body) => ResponseBody.fromString(
  jsonEncode(body),
  status,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

Map<String, Object?> _guidance({bool emergency = false, String? action}) => {
  'severity_level': emergency ? 'emergency' : 'medium',
  'troubleshooting_result': emergency
      ? 'Possible serious braking fault.'
      : 'Preliminary starting-system guidance.',
  'recommended_action':
      action ??
      (emergency ? _emergencyAction : 'Arrange qualified assessment.'),
  'safety_warning': 'This does not confirm it is safe to drive.',
  'requires_assistance': true,
  'driving_safety_confirmed': false,
};

Map<String, Object?> _saved(
  Map<String, dynamic> payload, {
  bool replayed = false,
  bool emergency = false,
  int reportId = _createdId,
  int? returnedVehicleId,
  String? action,
}) {
  final categoryName = emergency
      ? 'Brakes and steering'
      : 'Starting and battery';
  final categoryCode = emergency ? 'brakes_steering' : _category;
  final category = {
    'id': emergency ? 4 : 3,
    'code': categoryCode,
    'name': categoryName,
  };
  final fault = {
    'id': emergency ? 41 : 31,
    'code': emergency ? 'braking_system' : 'weak_battery',
    'name': emergency ? 'Braking system' : 'Battery',
  };

  return {
    'message': replayed
        ? 'Previously saved troubleshooting report returned.'
        : 'Structured troubleshooting report created.',
    'persistence_confirmed': true,
    'issue_report_id': reportId,
    'replayed': replayed,
    'safety_notice': _notice,
    'issue_report': {
      'id': reportId,
      'submission_id': payload['submission_id'],
      'vehicle': {'id': returnedVehicleId ?? payload['vehicle_id']},
      'issue_category': category,
      'possible_fault_area': fault,
      ..._guidance(emergency: emergency, action: action),
      'diagnostic_snapshot': {
        'questionnaire_version': payload['questionnaire_version'],
        'reported_category_code': payload['category_code'],
        'effective_category_code': categoryCode,
        'vehicle_type_at_evaluation': 'car',
        'fuel_type_at_evaluation': 'electric',
        'accepted_references': {
          'effective_category': category,
          'possible_fault_area': fault,
        },
      },
    },
  };
}

typedef _SubmitResponder = FutureOr<ResponseBody> Function(
  RequestOptions options,
  Map<String, dynamic> payload,
);

class _DiagnosticAdapter implements HttpClientAdapter {
  final calls = <RequestOptions>[];
  final submissions = <Map<String, dynamic>>[];

  int accountId = 1;
  String role = 'driver';
  String fuel = 'electric';
  bool categoriesActive = true;
  Object? safetyNotice = _notice;
  String introduction = _notice;
  int question401s = 0;
  int category401s = 0;
  _SubmitResponder? onSubmit;
  FutureOr<ResponseBody> Function(RequestOptions)? onEligibility;
  String? blockingRequestStatus;
  Future<void> Function()? beforeQuestions;
  int eligibilityReplies = 0;

  int get activeVehicleId => accountId * 10 + 7;
  int get archivedVehicleId => accountId * 10 + 8;

  List<RequestOptions> forPath(String path) =>
      calls.where((call) => call.uri.path == path).toList();

  int get assistanceRequests => calls
      .where((call) => call.uri.path.startsWith('/api/service-requests/'))
      .length;

  Map<String, Object?> get _user => {
    'id': accountId,
    'username': 'Fixture Account $accountId',
    'email': 'fixture-$accountId@example.test',
    'role': role,
    'phone_number': '+447700900101',
    'is_email_verified': true,
    'profile_image': null,
  };

  Map<String, Object?> _vehicle(int id, {required bool active}) => {
    'id': id,
    'registration_number': 'TEST $id',
    'make': 'Fixture',
    'model': 'Hatchback',
    'year': 2024,
    'vehicle_type': 'car',
    'fuel_type': fuel,
    'is_active': active,
    'created_at': '2026-01-01T00:00:00Z',
    'updated_at': '2026-01-01T00:00:00Z',
  };

  Map<String, Object?> _question(
    String id,
    String prompt, {
    bool safety = true,
  }) => {
    'id': id,
    'prompt': prompt,
    'safety_critical': safety,
    'choices': _choices,
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add(options);

    switch (options.uri.path) {
      case ApiConfig.loginEndpoint:
        return _json(200, {
          'access': 'fixture-access-$accountId',
          'refresh': 'fixture-refresh-$accountId',
          'user': _user,
        });
      case ApiConfig.meEndpoint:
        return _json(200, _user);
      case ApiConfig.tokenRefreshEndpoint:
        return _json(200, {'access': 'fixture-renewed-$accountId'});
      case ApiConfig.vehiclesEndpoint:
        return _json(200, [
          _vehicle(activeVehicleId, active: true),
          _vehicle(archivedVehicleId, active: false),
        ]);
      case ApiConfig.diagnosticCategoriesEndpoint:
        if (category401s > 0) {
          category401s--;
          return _json(401, {'detail': 'Fixture access expired.'});
        }
        return _json(200, [
          if (categoriesActive)
            {
              'id': 3,
              'code': _category,
              'name': 'Starting and battery',
              'description': 'Fixture category',
            },
        ]);
      case ApiConfig.diagnosticQuestionsEndpoint:
        final questionsBarrier = beforeQuestions;
        if (questionsBarrier != null) {
          await questionsBarrier();
        }
        if (question401s > 0) {
          question401s--;
          return _json(401, {'detail': 'Fixture access expired.'});
        }
        return _json(200, {
          'vehicle_id': activeVehicleId,
          'issue_category_id': 3,
          'category_code': _category,
          'category_label': 'Starting and battery',
          'questionnaire_version': '1',
          'vehicle_type': 'car',
          'fuel_type': fuel,
          'introduction': introduction,
          'safety_notice': safetyNotice,
          'questions': [
            _question('smoke_or_fire', 'Did you already notice smoke?'),
            _question('braking_loss', 'Did you experience loss of braking?'),
            if (fuel == 'electric')
              _question(
                'electrical_danger',
                'Did you already notice electrical damage?',
              )
            else
              _question(
                'suspected_fuel_leak',
                'Did you already notice a fuel smell?',
              ),
            _question(
              'weak_lights',
              'Did the dashboard lights look weak?',
              safety: false,
            ),
          ],
        });
      case ApiConfig.diagnosticTroubleshootEndpoint:
        if (options.method != 'POST' || requestStream == null) {
          throw StateError('Expected a JSON diagnostic POST.');
        }
        final bytes = await requestStream.expand((chunk) => chunk).toList();
        final payload = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        submissions.add(payload);
        final responder = onSubmit;
        if (responder != null) return await responder(options, payload);
        return _json(201, _saved(payload));
      case ApiConfig.assistanceEligibilityEndpoint:
        if (options.method != 'GET') {
          throw StateError('Eligibility must be a read-only GET.');
        }
        final eligibilityResponder = onEligibility;
        final eligibilityResponse = eligibilityResponder == null
            ? _eligibilityReply()
            : await eligibilityResponder(options);
        eligibilityReplies++;
        return eligibilityResponse;
      case ApiConfig.logoutEndpoint:
        if (options.method != 'POST') {
          throw StateError('Logout must use POST.');
        }
        return _json(200, {'message': 'Fixture logout confirmed.'});
      case ApiConfig.serviceRequestsEndpoint:
        if (options.method != 'GET') {
          throw StateError('This navigation fixture permits request GET only.');
        }
        final status = blockingRequestStatus;
        return _json(200, [
          if (status != null)
            {
              'id': 120,
              'vehicle': _vehicle(activeVehicleId, active: true),
              'issue_report': {
                'id': 91,
                'description': 'Car stopped safely.',
              },
              'issue_category_name': 'Starting and battery',
              'status': status,
              'status_display': status,
              'assistance_type': 'assessment',
              'breakdown_latitude': '6.914000',
              'breakdown_longitude': '79.965000',
              'breakdown_address': 'Test roadside location',
              'driver_notes': '',
              'payment_eligible': false,
              'requested_at': '2026-11-21T10:00:00Z',
              'status_history': [
                {
                  'id': 1,
                  'status': 'requested',
                  'note': 'Driver created request.',
                  'created_at': '2026-11-21T10:00:00Z',
                },
              ],
            },
        ]);
      default:
        throw StateError('Unexpected fixture endpoint: ${options.uri.path}');
    }
  }

  @override
  void close({bool force = false}) {}
}

class _Harness {
  _Harness() {
    dio = Dio(BaseOptions(baseUrl: ApiConfig.baseUrl));
    dio.httpClientAdapter = adapter;
    api = ApiClient(storage, dio: dio);
    auth = AuthService(api, storage);
    session = SessionController(auth);
    vehicles = VehicleService(api);
    diagnostics = DiagnosticService(api);
    assistance = AssistanceService(api);
    requests = DriverRequestsService(api);
    location = DriverLocationService();
    api.setRuntimeRenewalCallback(session.renewAuthenticatedSession);
    addTearDown(() {
      session.dispose();
      dio.close(force: true);
    });
  }

  final adapter = _DiagnosticAdapter();
  final storage = _MemoryStorage();
  late final Dio dio;
  late final ApiClient api;
  late final AuthService auth;
  late final SessionController session;
  late final VehicleService vehicles;
  late final DiagnosticService diagnostics;
  late final AssistanceService assistance;
  late final DriverRequestsService requests;
  late final DriverLocationService location;

  Future<bool> signIn({int id = 1, String role = 'driver'}) {
    adapter.accountId = id;
    adapter.role = role;
    return session.login(
      email: 'fixture-$id@example.test',
      password: 'fixture-only-password',
    );
  }

  Future<void> mount(
    WidgetTester tester, {
    String role = 'driver',
    bool signInInWidgetZone = false,
  }) async {
    if (signInInWidgetZone) {
      bool? signedIn;
      Type? loginErrorType;

      // This test renews credentials from a widget callback. Start
      // sign-in in that same zone so the two operations do not mix
      // real-async and fake-async storage work.
      unawaited(
        signIn(role: role).then<void>(
          (result) {
            signedIn = result;
          },
          onError: (Object error, StackTrace _) {
            loginErrorType = error.runtimeType;
          },
        ),
      );

      for (
        var turn = 0;
        turn < 20 && signedIn == null && loginErrorType == null;
        turn++
      ) {
        await tester.pump(Duration.zero);
      }

      expect(loginErrorType, isNull, reason: 'Fixture sign-in threw.');
      expect(
        signedIn,
        isTrue,
        reason: 'Fixture sign-in did not succeed in the widget test zone.',
      );
    } else {
      // Preserve the existing setup for all other tests.
      expect(await tester.runAsync(() => signIn(role: role)), isTrue);
    }

    await tester.pumpWidget(
      AssistanceMapTileLayerScope(
        // Tests never call OpenStreetMap's public tile servers.
        layer: const ColoredBox(color: Color(0xFFEEEEEE)),
        child: MultiProvider(
          providers: [
            Provider<AuthService>.value(value: auth),
            Provider<VehicleService>.value(value: vehicles),
            Provider<DiagnosticService>.value(value: diagnostics),
            Provider<AssistanceService>.value(value: assistance),
            Provider<DriverRequestsService>.value(value: requests),
            Provider<DriverLocationService>.value(value: location),
            ChangeNotifierProvider<SessionController>.value(value: session),
          ],
          child: const RoadAssistApp(),
        ),
      ),
    );
    await _settle(tester);
  }

  Future<DiagnosticQuestionnaire> readQuestionnaire() async {
    final vehicle = (await vehicles.listVehicles()).firstWhere(
      (v) => v.isActive,
    );
    final category = (await diagnostics.listCategories()).single;
    return diagnostics.getQuestionnaire(vehicle, category);
  }
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle(
    const Duration(milliseconds: 16),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 5),
  );
}

Future<void> _tap(
  WidgetTester tester,
  String id, {
  bool settle = true,
  String Function()? trace,
}) async {
  final finder = _key(id);
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.tap(finder);

  if (!settle) return;

  try {
    await _settle(tester);
  } on FlutterError {
    final details = trace?.call();
    debugPrint(
      'Widget did not settle after tapping "$id".'
      '${details == null ? '' : ' $details'}',
    );
    rethrow;
  }
}

Future<void> _openQuestions(WidgetTester tester, _Harness h) async {
  await _tap(tester, _entry);
  await _tap(tester, 'diagnostic_vehicle_${h.adapter.activeVehicleId}');
  await _tap(tester, 'diagnostic_category_$_category');
  await _tap(tester, 'diagnostic_choose_guidance');
}

Future<void> _describe(WidgetTester tester) async {
  final field = _key('diagnostic_description');
  await tester.ensureVisible(field);
  await tester.enterText(field, 'Observed this before stopping.');
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() reached, {
  required String Function() trace,
}) async {
  for (var frame = 0; frame < 20 && !reached(); frame++) {
    // Run timers already due without advancing fake time or waiting
    // for the progress indicator to settle.
    await tester.pump(Duration.zero);
  }
  expect(
    reached(),
    isTrue,
    reason: 'The fixture did not decode the diagnostic POST. ${trace()}',
  );
}

String _diagnosticTrace(_DiagnosticAdapter adapter) {
  final postCalls = adapter.forPath(ApiConfig.diagnosticTroubleshootEndpoint);
  final routes = adapter.calls
      .map((call) => '${call.method} ${call.uri.path}')
      .join(' -> ');

  return 'POST adapter entries: ${postCalls.length}; '
      'decoded POST bodies: ${adapter.submissions.length}; '
      'adapter route order: $routes';
}

Future<void> _androidBack(WidgetTester tester, {bool settle = true}) async {
  expect(await tester.binding.handlePopRoute(), isTrue);
  if (settle) {
    await _settle(tester);
  } else {
    await tester.pump(Duration.zero);
  }
}

ResponseBody _eligibilityReply([String reason = 'eligible']) =>
    _json(200, {'eligible': reason == 'eligible', 'reason': reason});

class _ReadBarrier {
  _ReadBarrier() {
    addTearDown(release);
  }

  final _release = Completer<void>();
  bool entered = false;

  Future<void> pause() {
    entered = true;
    return _release.future;
  }

  void release() {
    if (!_release.isCompleted) {
      _release.complete();
    }
  }
}

Future<void> _openAssistanceChoice(WidgetTester tester, _Harness h) async {
  await _tap(tester, _entry);
  await _tap(tester, 'diagnostic_vehicle_${h.adapter.activeVehicleId}');
  await _tap(tester, 'diagnostic_category_$_category');
}

Future<void> _saveEmergencyGuidance(WidgetTester tester, _Harness h) async {
  h.adapter.onSubmit = (_, payload) =>
      _json(201, _saved(payload, emergency: true));
  await _openQuestions(tester, h);
  await _tap(tester, 'diagnostic_braking_loss_yes');
  await _tap(tester, _submit);
  expect(_key('diagnostic_saved_report'), findsOneWidget);
  expect(_key('diagnostic_severity_emergency'), findsOneWidget);
  expect(h.adapter.submissions, hasLength(1));
}

void _expectEligibilityReads(_Harness h, int count) {
  final calls = h.adapter.forPath(ApiConfig.assistanceEligibilityEndpoint);
  expect(calls, hasLength(count));
  for (final call in calls) {
    expect(call.method, 'GET');
    expect(call.data, isNull);
  }
}

void _expectNoAssistanceMutation(_Harness h) {
  expect(
    h.adapter
        .forPath(ApiConfig.serviceRequestsEndpoint)
        .where((call) => call.method.toUpperCase() == 'POST'),
    isEmpty,
  );
  expect(h.adapter.forPath(ApiConfig.diagnosticSkipEndpoint), isEmpty);
}

Future<void> _navigateWithoutSettling(WidgetTester tester, String key) async {
  await _tap(tester, key, settle: false);
  await tester.pump(Duration.zero);
}

void main() {
  for (final reason in ['active_request', 'payment_required']) {
    testWidgets('direct $reason blocks early and opens real My Requests', (
      tester,
    ) async {
      final h = _Harness();
      h.adapter.onEligibility = (_) => _eligibilityReply(reason);
      if (reason == 'active_request') {
        h.adapter.blockingRequestStatus = 'matched';
      }
      await h.mount(tester);
      await _openAssistanceChoice(tester, h);

      await _tap(tester, 'diagnostic_choose_direct_assistance');

      _expectEligibilityReads(h, 1);
      _expectNoAssistanceMutation(h);
      expect(h.adapter.submissions, isEmpty);
      expect(_key('diagnostic_direct_not_submitted'), findsNothing);
      expect(find.byType(DriverAssistanceFlow), findsNothing);
      expect(_key('diagnostic_choose_guidance'), findsOneWidget);

      if (reason == 'active_request') {
        expect(
          find.textContaining('assistance request in progress'),
          findsOneWidget,
        );
      } else {
        expect(
          find.textContaining('A completed service still needs payment'),
          findsOneWidget,
        );
        expect(
          find.textContaining('available payment options'),
          findsOneWidget,
        );
      }

      // Both unpaid-completed and currently-active requests must have the
      // same visible red warning treatment; the copy and target tab differ.
      final warning = _key('diagnostic_assistance_eligibility_notice');
      expect(warning, findsOneWidget);
      final alertCard = tester.widget<Card>(
        find.ancestor(of: warning, matching: find.byType(Card)).first,
      );
      expect(alertCard.color, const Color(0xFFFFF1F1));
      expect(alertCard.shape, isA<RoundedRectangleBorder>());
      final alertBorder = (alertCard.shape! as RoundedRectangleBorder).side;
      expect(alertBorder.color, const Color(0xFFDC9A9A));
      expect(alertBorder.width, 1.2);
      final warningText = tester.widget<Text>(
        find.descendant(of: warning, matching: find.byType(Text)),
      );
      expect(warningText.style?.fontWeight, FontWeight.w600);
      expect(
        warningText.style?.color,
        Theme.of(tester.element(warning)).colorScheme.error,
      );

      await _tap(tester, 'diagnostic_eligibility_my_requests');
      expect(_key('driver_my_requests'), findsOneWidget);
      expect(
        tester
            .widget<NavigationBar>(_key('account_home_profile_navigation'))
            .selectedIndex,
        2,
      );
      expect(
        h.adapter.forPath(ApiConfig.serviceRequestsEndpoint)
            .every((call) => call.method == 'GET'),
        isTrue,
      );

      await _tap(tester, 'account_home_button');
      await _tap(tester, _entry);
      expect(_key('diagnostic_choose_guidance'), findsOneWidget);

      // Blocking assistance must not block diagnostic safety questions.
      await _tap(tester, 'diagnostic_choose_guidance');
      final questions = h.adapter
          .forPath(ApiConfig.diagnosticQuestionsEndpoint)
          .single;
      expect(questions.queryParameters['vehicle_id'].toString(), '17');
      expect(questions.queryParameters['category_code'], _category);
      expect(_key('diagnostic_smoke_or_fire_yes'), findsOneWidget);
      _expectEligibilityReads(h, 1);
      _expectNoAssistanceMutation(h);
      expect(h.adapter.submissions, isEmpty);
    });
  }

  for (final failure in ['network', '401', 'malformed']) {
    testWidgets('direct $failure fails closed and explicit retry uses GET', (
      tester,
    ) async {
      final h = _Harness();
      var failing = true;
      h.adapter.onEligibility = (options) {
        if (!failing) return _eligibilityReply();
        if (failure == 'network') {
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          );
        }
        if (failure == '401') {
          return _json(401, {'detail': 'Fixture access expired.'});
        }
        return _json(200, {'eligible': true, 'reason': 'active_request'});
      };

      await h.mount(tester, signInInWidgetZone: true);
      await _openAssistanceChoice(tester, h);
      await _tap(tester, 'diagnostic_choose_direct_assistance');

      final failedReads = failure == '401' ? 2 : 1;
      _expectEligibilityReads(h, failedReads);
      expect(
        h.adapter.forPath(ApiConfig.tokenRefreshEndpoint),
        hasLength(failure == '401' ? 1 : 0),
      );
      expect(_key('diagnostic_retry_assistance_eligibility'), findsOneWidget);
      expect(_key('diagnostic_direct_not_submitted'), findsNothing);
      expect(find.byType(DriverAssistanceFlow), findsNothing);
      expect(h.adapter.submissions, isEmpty);
      _expectNoAssistanceMutation(h);

      failing = false;
      await _tap(tester, 'diagnostic_retry_assistance_eligibility');

      _expectEligibilityReads(h, failedReads + 1);
      expect(_key('diagnostic_direct_not_submitted'), findsOneWidget);
      expect(_key('diagnostic_retry_assistance_eligibility'), findsNothing);

      await _tap(tester, 'diagnostic_open_direct_assistance_form');
      final flow = tester.widget<DriverAssistanceFlow>(
        find.byType(DriverAssistanceFlow),
      );
      expect(flow.vehicleId, 17);
      expect(flow.categoryCode, _category);
      expect(flow.knownIssueReportId, isNull);
      _expectEligibilityReads(h, failedReads + 1);
      _expectNoAssistanceMutation(h);
      expect(h.adapter.submissions, isEmpty);
    });
  }

  testWidgets('pending eligibility is single-flight and Back is guarded', (
    tester,
  ) async {
    final h = _Harness();
    final barrier = _ReadBarrier();
    h.adapter.onEligibility = (_) async {
      await barrier.pause();
      return _eligibilityReply();
    };

    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    final originalAction = tester
        .widget<FilledButton>(_key('diagnostic_choose_direct_assistance'))
        .onPressed!;

    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    originalAction();
    await _pumpUntil(
      tester,
      () => barrier.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    _expectEligibilityReads(h, 1);
    expect(
      find.text('Checking whether you can request assistance…'),
      findsOneWidget,
    );
    expect(
      tester.widget<IconButton>(_key('diagnostic_back_button')).onPressed,
      isNull,
    );
    await _androidBack(tester, settle: false);
    expect(_key('diagnostic_questionnaire'), findsOneWidget);
    expect(find.byType(DriverAssistanceFlow), findsNothing);
    _expectNoAssistanceMutation(h);

    barrier.release();
    await _settle(tester);
    expect(_key('diagnostic_direct_not_submitted'), findsOneWidget);

    await _tap(tester, 'diagnostic_open_direct_assistance_form');
    final flow = tester.widget<DriverAssistanceFlow>(
      find.byType(DriverAssistanceFlow),
    );
    expect(flow.vehicleId, 17);
    expect(flow.categoryCode, _category);
    expect(flow.knownIssueReportId, isNull);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);
  });

  for (final reason in ['active_request', 'payment_required']) {
    testWidgets('saved emergency guidance survives $reason restriction', (
      tester,
    ) async {
      final h = _Harness();
      await h.mount(tester);
      await _saveEmergencyGuidance(tester, h);
      final originalBody = jsonDecode(jsonEncode(h.adapter.submissions.single));
      h.adapter.onEligibility = (_) => _eligibilityReply(reason);

      await _tap(tester, 'diagnostic_assistance_review');

      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(_key('diagnostic_severity_emergency'), findsOneWidget);
      expect(find.text(_emergencyAction), findsOneWidget);
      expect(_key('diagnostic_assistance_eligibility_notice'), findsOneWidget);
      expect(find.byType(DriverAssistanceFlow), findsNothing);
      expect(h.adapter.submissions, hasLength(1));
      expect(h.adapter.submissions.single, originalBody);
      _expectEligibilityReads(h, 1);
      _expectNoAssistanceMutation(h);

      await _androidBack(tester);
      expect(_key(_entry), findsOneWidget);
      await _tap(tester, _entry);
      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(_key('diagnostic_severity_emergency'), findsOneWidget);

      h.adapter.onEligibility = (_) => _eligibilityReply();
      await _tap(tester, 'diagnostic_assistance_review');

      final flow = tester.widget<DriverAssistanceFlow>(
        find.byType(DriverAssistanceFlow),
      );
      expect(flow.knownIssueReportId, _createdId);
      expect(flow.vehicleId, 17);
      expect(h.adapter.submissions, hasLength(1));
      expect(h.adapter.submissions.single, originalBody);
      _expectEligibilityReads(h, 2);
      _expectNoAssistanceMutation(h);
    });
  }

  testWidgets('guided network retry preserves report and emergency advice', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _saveEmergencyGuidance(tester, h);
    final originalBody = jsonDecode(jsonEncode(h.adapter.submissions.single));
    var failing = true;
    h.adapter.onEligibility = (options) {
      if (failing) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        );
      }
      return _eligibilityReply();
    };

    await _tap(tester, 'diagnostic_assistance_review');

    expect(_key('diagnostic_retry_assistance_eligibility'), findsOneWidget);
    expect(_key('diagnostic_saved_report'), findsOneWidget);
    expect(_key('diagnostic_severity_emergency'), findsOneWidget);
    expect(find.text(_emergencyAction), findsOneWidget);
    expect(h.adapter.submissions.single, originalBody);

    failing = false;
    await _tap(tester, 'diagnostic_retry_assistance_eligibility');

    final flow = tester.widget<DriverAssistanceFlow>(
      find.byType(DriverAssistanceFlow),
    );
    expect(flow.knownIssueReportId, _createdId);
    expect(flow.vehicleId, 17);
    expect(h.adapter.submissions, hasLength(1));
    expect(h.adapter.submissions.single, originalBody);
    _expectEligibilityReads(h, 2);
    _expectNoAssistanceMutation(h);
  });

  for (final nextAccount in [1, 2]) {
    testWidgets(
      'pending eligibility cannot survive fresh login as account $nextAccount',
      (tester) async {
        final h = _Harness();
        final barrier = _ReadBarrier();
        h.adapter.onEligibility = (_) async {
          await barrier.pause();
          return _eligibilityReply();
        };

        await h.mount(tester);
        final oldScope = h.session.captureProfileAccountScope();
        expect(oldScope, isNotNull);
        await _openAssistanceChoice(tester, h);
        await _tap(
          tester,
          'diagnostic_choose_direct_assistance',
          settle: false,
        );
        await _pumpUntil(
          tester,
          () => barrier.entered,
          trace: () => _diagnosticTrace(h.adapter),
        );

        expect(await tester.runAsync(() => h.signIn(id: nextAccount)), isTrue);
        await tester.pump();
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);

        barrier.release();
        await _settle(tester);

        expect(
          find.byType(DriverAssistanceFlow, skipOffstage: false),
          findsNothing,
        );
        expect(_key('diagnostic_direct_not_submitted'), findsNothing);

        await _tap(tester, _entry);
        expect(
          _key('diagnostic_vehicle_${nextAccount * 10 + 7}'),
          findsOneWidget,
        );
        expect(_key('diagnostic_assistance_eligibility_notice'), findsNothing);
        _expectEligibilityReads(h, 1);
        _expectNoAssistanceMutation(h);
      },
    );
  }

  testWidgets('logout invalidates pending eligibility', (tester) async {
    final h = _Harness();
    final barrier = _ReadBarrier();
    h.adapter.onEligibility = (_) async {
      await barrier.pause();
      return _eligibilityReply();
    };

    await h.mount(tester);
    final oldScope = h.session.captureProfileAccountScope();
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => barrier.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    await tester.runAsync(() => h.session.logout());
    await tester.pump();
    expect(h.session.isAuthenticated, isFalse);
    expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);

    barrier.release();
    await _settle(tester);

    expect(
      find.byType(DriverAssistanceFlow, skipOffstage: false),
      findsNothing,
    );
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);
    expect(tester.takeException(), isNull);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('disposed screen ignores pending eligibility', (tester) async {
    final h = _Harness();
    final barrier = _ReadBarrier();
    h.adapter.onEligibility = (_) async {
      await barrier.pause();
      return _eligibilityReply();
    };

    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => barrier.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    barrier.release();
    await _settle(tester);

    expect(find.byType(DriverAssistanceFlow), findsNothing);
    expect(tester.takeException(), isNull);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('hide and reopen cannot accept the old eligibility result', (
    tester,
  ) async {
    final h = _Harness();
    final barrier = _ReadBarrier();
    h.adapter.onEligibility = (_) async {
      await barrier.pause();
      return _eligibilityReply();
    };

    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => barrier.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    await _navigateWithoutSettling(tester, 'account_home_button');
    await _navigateWithoutSettling(tester, _entry);

    barrier.release();
    await _settle(tester);

    expect(_key('diagnostic_choose_direct_assistance'), findsOneWidget);
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);
    expect(_key('diagnostic_assistance_eligibility_notice'), findsNothing);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('old eligibility completion cannot clear a newer check', (
    tester,
  ) async {
    final h = _Harness();
    final first = _ReadBarrier();
    final second = _ReadBarrier();
    var starts = 0;
    h.adapter.onEligibility = (_) async {
      starts++;
      if (starts == 1) {
        await first.pause();
        return _eligibilityReply();
      }
      await second.pause();
      return _eligibilityReply('payment_required');
    };

    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => first.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    await _navigateWithoutSettling(tester, 'account_home_button');
    await _navigateWithoutSettling(tester, _entry);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => second.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    first.release();
    await _pumpUntil(
      tester,
      () => h.adapter.eligibilityReplies == 1,
      trace: () => _diagnosticTrace(h.adapter),
    );
    await tester.pump(Duration.zero);

    expect(
      find.text('Checking whether you can request assistance…'),
      findsOneWidget,
    );
    expect(
      tester.widget<IconButton>(_key('diagnostic_back_button')).onPressed,
      isNull,
    );
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);

    second.release();
    await _settle(tester);

    expect(
      find.textContaining('A completed service still needs payment'),
      findsOneWidget,
    );
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);
    _expectEligibilityReads(h, 2);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('old eligibility cleanup cannot release diagnostic busy work', (
    tester,
  ) async {
    final h = _Harness();
    final eligibility = _ReadBarrier();
    final questions = _ReadBarrier();
    h.adapter.onEligibility = (_) async {
      await eligibility.pause();
      return _eligibilityReply();
    };
    h.adapter.beforeQuestions = questions.pause;

    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance', settle: false);
    await _pumpUntil(
      tester,
      () => eligibility.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    await _navigateWithoutSettling(tester, 'account_home_button');
    await _navigateWithoutSettling(tester, _entry);
    await _tap(tester, 'diagnostic_choose_guidance', settle: false);
    await _pumpUntil(
      tester,
      () => questions.entered,
      trace: () => _diagnosticTrace(h.adapter),
    );

    eligibility.release();
    await _pumpUntil(
      tester,
      () => h.adapter.eligibilityReplies == 1,
      trace: () => _diagnosticTrace(h.adapter),
    );
    await tester.pump(Duration.zero);

    expect(find.text('Working…'), findsOneWidget);
    expect(
      tester.widget<IconButton>(_key('diagnostic_back_button')).onPressed,
      isNull,
    );
    expect(_key('diagnostic_smoke_or_fire_yes'), findsNothing);
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);

    questions.release();
    await _settle(tester);

    expect(_key('diagnostic_smoke_or_fire_yes'), findsOneWidget);
    expect(
      tester.widget<IconButton>(_key('diagnostic_back_button')).onPressed,
      isNotNull,
    );
    _expectEligibilityReads(h, 1);
    expect(h.adapter.submissions, isEmpty);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('blocked accepted request opens the Active tab directly', (
    tester,
  ) async {
    final h = _Harness();
    h.adapter.onEligibility = (_) => _eligibilityReply('active_request');
    h.adapter.blockingRequestStatus = 'accepted';
    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance');
    await _tap(tester, 'diagnostic_eligibility_my_requests');

    expect(_key('driver_my_requests'), findsOneWidget);
    final tabBar = tester.widget<TabBar>(_key('driver_requests_tab_bar'));
    expect(tabBar.controller?.index ??
        DefaultTabController.of(tester.element(_key('driver_requests_tab_bar'))).index,
        1);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);
  });

  testWidgets('eligibility warning is accessible at 320 pixels and 2x text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final h = _Harness();
    h.adapter.onEligibility = (_) => _eligibilityReply('active_request');
    await h.mount(tester);
    await _openAssistanceChoice(tester, h);
    await _tap(tester, 'diagnostic_choose_direct_assistance');

    final notice = _key('diagnostic_assistance_eligibility_notice');
    expect(tester.widget<Semantics>(notice).properties.liveRegion, isTrue);

    final action = _key('diagnostic_eligibility_my_requests');
    await tester.ensureVisible(action);
    await tester.pump();
    final rect = tester.getRect(action);
    expect(rect.height, greaterThanOrEqualTo(48));
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(320));
    expect(tester.takeException(), isNull);
    _expectNoAssistanceMutation(h);
  });

  testWidgets(
    'Forwarded My Requests callback selects the real tab and retains flow',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);

      await _tap(tester, _entry);
      await _tap(tester, 'diagnostic_vehicle_${h.adapter.activeVehicleId}');
      await _tap(tester, 'diagnostic_category_$_category');
      await _tap(tester, 'diagnostic_choose_direct_assistance');
      await _tap(tester, 'diagnostic_open_direct_assistance_form');

      final flowFinder = find.byType(DriverAssistanceFlow);
      final originalState = tester.state<DriverAssistanceFlowState>(flowFinder);
      final openRequests = tester
          .widget<DriverAssistanceFlow>(flowFinder)
          .onOpenMyRequests;

      expect(openRequests, isNotNull);

      // Button eligibility is tested separately. Here exercise the actual
      // forwarded production callback without submitting or using GPS.
      openRequests!();
      await _settle(tester);

      expect(_key('driver_my_requests'), findsOneWidget);
      expect(
        tester
            .widget<NavigationBar>(_key('account_home_profile_navigation'))
            .selectedIndex,
        2,
      );

      final retainedFlow = find.byType(
        DriverAssistanceFlow,
        skipOffstage: false,
      );
      expect(retainedFlow, findsOneWidget);
      expect(
        tester.state<DriverAssistanceFlowState>(retainedFlow),
        same(originalState),
      );

      final requestCalls = h.adapter.forPath(ApiConfig.serviceRequestsEndpoint);
      expect(requestCalls, hasLength(1));
      expect(requestCalls.single.method, 'GET');
      expect(h.adapter.submissions, isEmpty);

      // Returning to diagnostics must not construct a fresh flow.
      await _tap(tester, 'account_home_button');
      await _tap(tester, _entry);
      expect(
        tester.state<DriverAssistanceFlowState>(
          find.byType(DriverAssistanceFlow),
        ),
        same(originalState),
      );

      // An obsolete shell callback cannot redirect Account B.
      expect(await tester.runAsync(() => h.signIn(id: 2)), isTrue);
      await tester.pump();
      await _settle(tester);

      openRequests();
      await _settle(tester);

      expect(h.session.currentUser?.id, 2);
      expect(
        tester
            .widget<NavigationBar>(_key('account_home_profile_navigation'))
            .selectedIndex,
        0,
      );
      expect(_key('driver_my_requests'), findsNothing);
      expect(
        h.adapter.forPath(ApiConfig.serviceRequestsEndpoint),
        hasLength(1),
      );
    },
  );

  for (final role in ['provider', 'admin']) {
    testWidgets('$role cannot open Driver troubleshooting', (tester) async {
      final h = _Harness();
      await h.mount(tester, role: role);

      expect(_key(_entry), findsNothing);
      expect(_key('diagnostic_questionnaire'), findsNothing);
      expect(h.adapter.forPath(ApiConfig.vehiclesEndpoint), isEmpty);
      expect(
        h.adapter.forPath(ApiConfig.diagnosticCategoriesEndpoint),
        isEmpty,
      );
      expect(h.adapter.submissions, isEmpty);
    });
  }

  testWidgets('direct assistance choice does not start diagnostic requests', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _tap(tester, _entry);
    await _tap(tester, 'diagnostic_vehicle_${h.adapter.activeVehicleId}');
    await _tap(tester, 'diagnostic_category_$_category');

    expect(_key('diagnostic_choose_direct_assistance'), findsOneWidget);
    expect(_key('diagnostic_choose_guidance'), findsOneWidget);
    expect(_key('diagnostic_smoke_or_fire_yes'), findsNothing);
    expect(h.adapter.forPath(ApiConfig.diagnosticQuestionsEndpoint), isEmpty);

    await _tap(tester, 'diagnostic_choose_direct_assistance');
    expect(_key('diagnostic_direct_not_submitted'), findsOneWidget);
    expect(_key('diagnostic_choose_guidance'), findsNothing);
    expect(h.adapter.forPath(ApiConfig.diagnosticQuestionsEndpoint), isEmpty);
    expect(h.adapter.submissions, isEmpty);
    expect(h.adapter.assistanceRequests, 1);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);

    // Opening the real form is still NOT permission to send a request.
    await _tap(tester, 'diagnostic_open_direct_assistance_form');
    expect(_key('assistance_details_screen'), findsOneWidget);
    expect(_key('breakdown_detect_button'), findsOneWidget);
    expect(h.adapter.assistanceRequests, 1);
    _expectEligibilityReads(h, 1);
    _expectNoAssistanceMutation(h);
    await _androidBack(tester);
    expect(_key('diagnostic_choose_guidance'), findsOneWidget);
    expect(_key('diagnostic_direct_not_submitted'), findsNothing);

    await _tap(tester, 'diagnostic_choose_guidance');
    expect(_key('diagnostic_smoke_or_fire_yes'), findsOneWidget);
    expect(
      h.adapter.forPath(ApiConfig.diagnosticQuestionsEndpoint),
      hasLength(1),
    );
    expect(h.adapter.submissions, isEmpty);
  });

  testWidgets('arrow and Android Back move through diagnostic steps', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _openQuestions(tester, h);

    final arrow = _key('diagnostic_back_button');
    expect(tester.widget<IconButton>(arrow).tooltip, 'Go back');
    expect(tester.getSize(arrow).height, greaterThanOrEqualTo(48));

    final vehicleReads = h.adapter.forPath(ApiConfig.vehiclesEndpoint).length;
    final categoryReads = h.adapter
        .forPath(ApiConfig.diagnosticCategoriesEndpoint)
        .length;

    await _tap(tester, 'diagnostic_back_button');
    expect(_key('diagnostic_choose_guidance'), findsOneWidget);
    expect(_key('diagnostic_description'), findsNothing);

    await _androidBack(tester);
    expect(_key('diagnostic_category_$_category'), findsOneWidget);
    expect(_key('diagnostic_choose_guidance'), findsNothing);

    await _androidBack(tester);
    expect(
      _key('diagnostic_vehicle_${h.adapter.activeVehicleId}'),
      findsOneWidget,
    );
    expect(_key('diagnostic_category_$_category'), findsNothing);

    await _androidBack(tester);
    expect(_key(_entry), findsOneWidget);
    expect(_key('diagnostic_questionnaire'), findsNothing);

    expect(
      h.adapter.forPath(ApiConfig.vehiclesEndpoint),
      hasLength(vehicleReads),
    );
    expect(
      h.adapter.forPath(ApiConfig.diagnosticCategoriesEndpoint),
      hasLength(categoryReads),
    );
    expect(h.adapter.submissions, isEmpty);
  });

  testWidgets('Back preserves unsaved input until discard is confirmed', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await _openQuestions(tester, h);
    await _tap(tester, 'diagnostic_smoke_or_fire_unsure');
    await _describe(tester);

    await _androidBack(tester);
    expect(_key('diagnostic_discard_answers_prompt'), findsOneWidget);
    expect(_key(_submit), findsNothing);

    await _tap(tester, 'diagnostic_keep_editing');
    expect(
      tester
          .widget<ChoiceChip>(_key('diagnostic_smoke_or_fire_unsure'))
          .selected,
      isTrue,
    );
    expect(
      tester.widget<TextField>(_key('diagnostic_description')).controller?.text,
      'Observed this before stopping.',
    );

    await _tap(tester, 'diagnostic_back_button');
    await _tap(tester, 'diagnostic_discard_answers');
    expect(_key('diagnostic_choose_guidance'), findsOneWidget);
    expect(_key('diagnostic_description'), findsNothing);
    expect(
      _key('diagnostic_vehicle_${h.adapter.activeVehicleId}'),
      findsNothing,
    );

    await _tap(tester, 'diagnostic_choose_guidance');
    expect(
      tester
          .widget<ChoiceChip>(_key('diagnostic_smoke_or_fire_unsure'))
          .selected,
      isFalse,
    );
    expect(
      tester.widget<TextField>(_key('diagnostic_description')).controller?.text,
      isEmpty,
    );
    expect(h.adapter.submissions, isEmpty);
  });

  testWidgets('Back blocks a pending POST and preserves its confirmed retry', (
    tester,
  ) async {
    final h = _Harness();
    final release = Completer<void>();

    h.adapter.onSubmit = (_, payload) async {
      if (h.adapter.submissions.length == 1) {
        await release.future;
        return _json(503, {
          'code': 'saved_report_response_unavailable',
          'persistence_confirmed': true,
          'issue_report_id': _createdId,
          'replayed': false,
          'safety_notice': _notice,
          'preliminary_guidance': _guidance(emergency: true),
        });
      }
      return _json(200, _saved(payload, replayed: true, emergency: true));
    };

    try {
      await h.mount(tester);
      await _openQuestions(tester, h);
      await _tap(tester, 'diagnostic_braking_loss_yes');
      await _tap(tester, _submit, settle: false);
      await _pumpUntil(
        tester,
        () => h.adapter.submissions.length == 1,
        trace: () => _diagnosticTrace(h.adapter),
      );

      expect(
        tester.widget<IconButton>(_key('diagnostic_back_button')).onPressed,
        isNull,
      );
      await _androidBack(tester, settle: false);
      expect(_key('diagnostic_questionnaire'), findsOneWidget);
      expect(h.adapter.submissions, hasLength(1));

      release.complete();
      await _settle(tester);
      expect(_key('diagnostic_confirmed_save'), findsOneWidget);
      expect(_key('diagnostic_severity_emergency'), findsOneWidget);

      await _androidBack(tester);
      expect(_key(_entry), findsOneWidget);
      await _tap(tester, _entry);
      expect(_key('diagnostic_confirmed_save'), findsOneWidget);
      expect(_key('diagnostic_severity_emergency'), findsOneWidget);
      expect(h.adapter.submissions, hasLength(1));

      await _tap(tester, _retry);
      expect(h.adapter.submissions, hasLength(2));
      expect(h.adapter.submissions.last, h.adapter.submissions.first);
      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(h.adapter.assistanceRequests, 0);
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });

  testWidgets('Driver loads active vehicles before requesting categories', (
    tester,
  ) async {
    final h = _Harness();
    h.adapter.categoriesActive = false;
    await h.mount(tester);

    expect(_key(_entry), findsOneWidget);
    expect(h.adapter.forPath(ApiConfig.vehiclesEndpoint), isEmpty);
    await _tap(tester, _entry);

    expect(
      _key('diagnostic_vehicle_${h.adapter.activeVehicleId}'),
      findsOneWidget,
    );
    expect(
      _key('diagnostic_vehicle_${h.adapter.archivedVehicleId}'),
      findsNothing,
    );
    expect(h.adapter.forPath(ApiConfig.diagnosticCategoriesEndpoint), isEmpty);

    await _tap(tester, 'diagnostic_vehicle_${h.adapter.activeVehicleId}');
    expect(
      find.text('No diagnostic categories are available right now.'),
      findsOneWidget,
    );
    expect(h.adapter.forPath(ApiConfig.diagnosticQuestionsEndpoint), isEmpty);

    h.adapter.categoriesActive = true;
    await _tap(tester, 'diagnostic_retry_categories');
    expect(_key('diagnostic_category_$_category'), findsOneWidget);
    expect(
      h.adapter.forPath(ApiConfig.diagnosticCategoriesEndpoint),
      hasLength(2),
    );
    expect(h.adapter.submissions, isEmpty);
  });

  for (final fuel in ['electric', 'petrol']) {
    testWidgets(
      '$fuel questions and server notices render without duplicates',
      (tester) async {
        final h = _Harness();
        h.adapter.fuel = fuel;
        if (fuel == 'petrol') {
          h.adapter.introduction = 'Answer about the current incident only.';
        }
        await h.mount(tester);
        await _openQuestions(tester, h);

        final panel = _key('diagnostic_safety_notice');
        expect(tester.widget<Card>(panel).color, const Color(0xFFFFF2DA));
        expect(
          find.descendant(of: panel, matching: find.text(_notice)),
          findsOneWidget,
        );
        expect(find.text(_notice), findsOneWidget);
        expect(find.text(h.adapter.introduction), findsOneWidget);
        expect(find.text('Yes'), findsWidgets);
        expect(find.text('No'), findsWidgets);
        expect(find.text('Not sure'), findsWidgets);
        expect(
          _key('diagnostic_electrical_danger_yes'),
          fuel == 'electric' ? findsOneWidget : findsNothing,
        );
        expect(
          _key('diagnostic_suspected_fuel_leak_yes'),
          fuel == 'petrol' ? findsOneWidget : findsNothing,
        );
        expect(find.textContaining('Use RoadAssist only when'), findsOneWidget);

        final request = h.adapter
            .forPath(ApiConfig.diagnosticQuestionsEndpoint)
            .single;
        expect(request.queryParameters, {
          'vehicle_id': h.adapter.activeVehicleId,
          'category_code': _category,
        });
        expect(h.adapter.submissions, isEmpty);
      },
    );
  }

  testWidgets(
    'safety instructions and answer controls fit at 320px and 2x text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      const safetyLines = [
        'Use RoadAssist only when you are stopped somewhere safe.',
        'Answer about this incident using what you have already observed.',
        'Do not restart, drive, dismantle, touch fluids or inspect unsafe '
            'components to obtain an answer.',
        'Choose Not sure when uncertain.',
        'If there is immediate danger, prioritize personal safety and '
            'contact local emergency services.',
      ];

      final h = _Harness();
      h.adapter.safetyNotice = safetyLines.join(' ');
      h.adapter.introduction = safetyLines.join(' ');
      await h.mount(tester);
      await _openQuestions(tester, h);

      final panel = _key('diagnostic_safety_notice');
      for (final line in safetyLines) {
        expect(
          find.descendant(of: panel, matching: find.text(line)),
          findsOneWidget,
        );
      }
      expect(find.text(safetyLines.join(' ')), findsNothing);

      for (final answer in ['yes', 'no', 'unsure']) {
        final control = _key('diagnostic_smoke_or_fire_$answer');
        expect(control, findsOneWidget);
        expect(tester.getSize(control).height, greaterThanOrEqualTo(48));
      }

      await _tap(tester, 'diagnostic_smoke_or_fire_unsure');
      final selected = tester.widget<ChoiceChip>(
        _key('diagnostic_smoke_or_fire_unsure'),
      );
      expect(selected.selected, isTrue);
      expect(selected.showCheckmark, isTrue);
      expect(_key('diagnostic_weak_lights_yes'), findsNothing);

      expect(tester.takeException(), isNull);
      expect(h.adapter.submissions, isEmpty);
      expect(h.adapter.assistanceRequests, 0);
    },
  );

  testWidgets('invalid safety notice fails closed with local instructions', (
    tester,
  ) async {
    final h = _Harness();
    h.adapter.safetyNotice = 123;
    await h.mount(tester);
    await _openQuestions(tester, h);

    expect(find.textContaining('Use RoadAssist only when'), findsOneWidget);
    expect(_key('diagnostic_retry_questions'), findsOneWidget);
    expect(_key('diagnostic_smoke_or_fire_yes'), findsNothing);
    expect(_key(_submit), findsNothing);
    expect(h.adapter.submissions, isEmpty);
  });

  testWidgets(
    'missing safety blocks POST; Not sure stays unsure in saved JSON',
    (tester) async {
      final h = _Harness();
      await h.mount(tester);
      await _openQuestions(tester, h);

      await _tap(tester, _submit);
      expect(
        find.textContaining('Answer every safety question'),
        findsOneWidget,
      );
      expect(h.adapter.submissions, isEmpty);

      await _tap(tester, 'diagnostic_smoke_or_fire_unsure');
      await _tap(tester, 'diagnostic_braking_loss_no');
      await _tap(tester, 'diagnostic_electrical_danger_no');
      await _describe(tester);
      await _tap(tester, _submit);

      final body = h.adapter.submissions.single;
      expect(body, {
        'submission_id': matches(_uuidV4),
        'questionnaire_version': '1',
        'vehicle_id': 17,
        'category_code': _category,
        'description': 'Observed this before stopping.',
        'answers': {
          'smoke_or_fire': 'unsure',
          'braking_loss': 'no',
          'electrical_danger': 'no',
        },
      });
      final request = h.adapter
          .forPath(ApiConfig.diagnosticTroubleshootEndpoint)
          .single;
      expect(request.contentType, startsWith(Headers.jsonContentType));
      expect(request.headers['Authorization'], 'Bearer fixture-access-1');
      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(
        tester.widget<Text>(_key('diagnostic_problem_area')).data,
        'Starting and battery',
      );
      expect(
        tester.widget<Text>(_key('diagnostic_possible_fault')).data,
        'Battery',
      );
      expect(find.text('Possible fault (preliminary)'), findsOneWidget);
      expect(find.text('Report 91'), findsNothing);
      expect(
        find.descendant(
          of: _key('diagnostic_saved_feedback'),
          matching: find.text('Report saved.'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget(_key('diagnostic_assistance_review')),
        isA<FilledButton>(),
      );

      // Finish the SnackBar entrance animation.
      await tester.pump(const Duration(milliseconds: 300));

      // Allow the 3-second SnackBar duration to expire.
      await tester.pump(const Duration(seconds: 4));

      // Finish the SnackBar dismissal animation.
      await tester.pump(const Duration(milliseconds: 300));

      expect(_key('diagnostic_saved_feedback'), findsNothing);
      expect(h.adapter.assistanceRequests, 0);

      await _tap(tester, 'diagnostic_assistance_review');
      expect(_key('assistance_details_screen'), findsOneWidget);
      expect(_key('breakdown_detect_button'), findsOneWidget);
      expect(h.adapter.assistanceRequests, 1);
      _expectEligibilityReads(h, 1);
      _expectNoAssistanceMutation(h);

      // Android Back leaves an unsent form without erasing the saved result.
      await _androidBack(tester);
      expect(_key('assistance_details_screen'), findsNothing);
      expect(_key('diagnostic_saved_report'), findsOneWidget);

      await _tap(tester, 'diagnostic_back_button');
      expect(_key(_entry), findsOneWidget);
      await _tap(tester, _entry);
      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(h.adapter.submissions, hasLength(1));
      expect(h.adapter.assistanceRequests, 1);
      _expectEligibilityReads(h, 1);
      _expectNoAssistanceMutation(h);
    },
  );

  testWidgets('early safety POST keeps emergency guidance on a 503', (
    tester,
  ) async {
    final h = _Harness();
    h.adapter.onSubmit = (_, _) => _json(503, {
      'code': 'reference_unavailable',
      'persistence_confirmed': false,
      'safety_notice': _notice,
      'preliminary_guidance': _guidance(emergency: true),
    });
    await h.mount(tester);
    await _openQuestions(tester, h);

    // Instructions should appear before the driver answers.
    expect(
      find.textContaining('If you answer Yes to a safety question'),
      findsOneWidget,
    );

    // Early submission should not be available yet.
    expect(_key('diagnostic_early_submit'), findsNothing);

    // Report a fictional braking emergency.
    await _tap(tester, 'diagnostic_braking_loss_yes');

    // Early submission becomes available immediately.
    expect(_key('diagnostic_early_submit'), findsOneWidget);

    await _tap(tester, 'diagnostic_early_submit');

    // Verify only the reported safety answer was submitted.
    final body = h.adapter.submissions.single;
    expect(body['answers'], {'braking_loss': 'yes'});
    expect(body['description'], isNotEmpty);

    // Emergency guidance must remain visible even on a 503.
    expect(_key('diagnostic_severity_emergency'), findsOneWidget);
    expect(find.text(_emergencyAction), findsOneWidget);
    expect(find.text('Recommended action'), findsOneWidget);
    expect(find.text('Safety warning'), findsOneWidget);

    // An unsuccessful save must not show a success confirmation.
    expect(_key('diagnostic_saved_feedback'), findsNothing);
    expect(_key('diagnostic_saved_report'), findsNothing);
    expect(_key('diagnostic_confirmed_save'), findsNothing);
    expect(_key('diagnostic_assistance_review'), findsNothing);
    expect(h.adapter.assistanceRequests, 0);
  });

  testWidgets(
    'confirmed 503 stays saved through failed retry and then replays',
    (tester) async {
      final h = _Harness();
      h.adapter.onSubmit = (options, payload) {
        switch (h.adapter.submissions.length) {
          case 1:
            return _json(503, {
              'code': 'saved_report_response_unavailable',
              'persistence_confirmed': true,
              'issue_report_id': _createdId,
              'replayed': false,
              'safety_notice': _notice,
              'preliminary_guidance': _guidance(emergency: true),
            });
          case 2:
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionError,
            );
          default:
            return _json(200, _saved(payload, replayed: true, emergency: true));
        }
      };
      await h.mount(tester);
      await _openQuestions(tester, h);
      await _tap(tester, 'diagnostic_braking_loss_yes');
      await _tap(tester, _submit);

      expect(_key('diagnostic_confirmed_save'), findsOneWidget);
      expect(find.text('Your report was saved.'), findsOneWidget);
      expect(find.text('Report 91 was saved.'), findsNothing);
      expect(_key('diagnostic_saved_feedback'), findsNothing);
      expect(_key('diagnostic_saved_report'), findsNothing);
      expect(_key('diagnostic_assistance_review'), findsNothing);
      expect(_key('diagnostic_severity_emergency'), findsOneWidget);

      await _tap(tester, _retry);
      expect(_key('diagnostic_confirmed_save'), findsOneWidget);
      expect(find.text('Your report was saved.'), findsOneWidget);
      expect(find.text('Report 91 was saved.'), findsNothing);
      expect(_key('diagnostic_saved_feedback'), findsNothing);
      expect(
        find.textContaining('The save could not be confirmed'),
        findsNothing,
      );

      await _tap(tester, _retry);
      expect(h.adapter.submissions, hasLength(3));
      for (final body in h.adapter.submissions.skip(1)) {
        expect(body, h.adapter.submissions.first);
      }
      expect(
        find.descendant(
          of: _key('diagnostic_saved_feedback'),
          matching: find.text('Previously saved report recovered.'),
        ),
        findsOneWidget,
      );
      expect(_key('diagnostic_saved_report'), findsOneWidget);
      expect(
        tester.widget<Text>(_key('diagnostic_problem_area')).data,
        'Brakes and steering',
      );
      expect(
        tester.widget<Text>(_key('diagnostic_possible_fault')).data,
        'Braking system',
      );
      expect(find.text('Report 91'), findsNothing);
      expect(_key('diagnostic_confirmed_save'), findsNothing);
      expect(h.adapter.assistanceRequests, 0);
    },
  );

  testWidgets(
    'pending POST is single-flight and offline retry keeps its body',
    (tester) async {
      final h = _Harness();
      final release = Completer<void>();
      h.adapter.onSubmit = (options, payload) async {
        if (h.adapter.submissions.length == 1) {
          await release.future;
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          );
        }
        return _json(200, _saved(payload, replayed: true));
      };

      try {
        await h.mount(tester);
        await _openQuestions(tester, h);
        await _tap(tester, 'diagnostic_braking_loss_yes');
        await _tap(tester, _submit, settle: false);
        await tester.tap(_key(_submit));
        await _pumpUntil(
          tester,
          () => h.adapter.submissions.isNotEmpty,
          trace: () => _diagnosticTrace(h.adapter),
        );
        expect(h.adapter.submissions, hasLength(1));

        release.complete();
        await _settle(tester);
        expect(
          find.textContaining('The save could not be confirmed'),
          findsOneWidget,
        );
        expect(_key('diagnostic_assistance_review'), findsNothing);

        await _tap(tester, 'account_home_button');
        await _tap(tester, _entry);
        expect(_key(_retry), findsOneWidget);
        expect(h.adapter.submissions, hasLength(1));
        await _tap(tester, _retry);

        expect(h.adapter.submissions, hasLength(2));
        expect(h.adapter.submissions.last, h.adapter.submissions.first);
        expect(find.text('Previously saved report recovered.'), findsOneWidget);
        expect(h.adapter.assistanceRequests, 0);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  testWidgets('manual retry after POST 401 renews via GET, then sends once', (
    tester,
  ) async {
    final h = _Harness();
    h.adapter.onSubmit = (_, payload) => h.adapter.submissions.length == 1
        ? _json(401, {'detail': 'Fixture access expired.'})
        : _json(201, _saved(payload));
    await h.mount(tester, signInInWidgetZone: true);
    await _openQuestions(tester, h);
    await _tap(tester, 'diagnostic_braking_loss_yes');
    await _tap(tester, _submit, trace: () => _diagnosticTrace(h.adapter));
    expect(h.adapter.submissions, hasLength(1));
    expect(h.adapter.forPath(ApiConfig.tokenRefreshEndpoint), isEmpty);
    expect(
      find.textContaining('This attempt was not authorized'),
      findsOneWidget,
    );

    h.adapter.category401s = 1;
    await _tap(tester, _retry, trace: () => _diagnosticTrace(h.adapter));
    expect(h.adapter.forPath(ApiConfig.tokenRefreshEndpoint), hasLength(1));
    expect(
      h.adapter.forPath(ApiConfig.diagnosticCategoriesEndpoint),
      hasLength(3),
    );
    expect(h.adapter.submissions, hasLength(2));
    expect(h.adapter.submissions.last, h.adapter.submissions.first);
    final post = h.adapter
        .forPath(ApiConfig.diagnosticTroubleshootEndpoint)
        .last;
    expect(post.headers['Authorization'], 'Bearer fixture-renewed-1');
    expect(_key('diagnostic_saved_report'), findsOneWidget);
    expect(h.adapter.assistanceRequests, 0);
  });

  testWidgets(
    'late Account A response cannot appear after Account B signs in',
    (tester) async {
      final h = _Harness();
      final release = Completer<void>();
      const oldAction = 'Account A fixture guidance must never appear for B.';
      h.adapter.onSubmit = (_, payload) async {
        await release.future;
        return _json(201, _saved(payload, emergency: true, action: oldAction));
      };

      try {
        await h.mount(tester);
        final oldScope = h.session.captureProfileAccountScope();
        expect(oldScope, isNotNull);
        await _openQuestions(tester, h);
        await _tap(tester, 'diagnostic_braking_loss_yes');
        await _tap(tester, _submit, settle: false);
        await _pumpUntil(
          tester,
          () => h.adapter.submissions.length == 1,
          trace: () => _diagnosticTrace(h.adapter),
        );
        expect(h.adapter.submissions.single['vehicle_id'], 17);

        expect(await tester.runAsync(() => h.signIn(id: 2)), isTrue);
        await tester.pump();
        expect(h.session.isProfileAccountScopeCurrent(oldScope), isFalse);
        expect(h.session.currentUser?.id, 2);

        release.complete();
        await tester.pump();
        await _settle(tester);

        expect(find.text(oldAction, skipOffstage: false), findsNothing);
        expect(_key('diagnostic_saved_report'), findsNothing);
        expect(_key('diagnostic_severity_emergency'), findsNothing);

        await _tap(tester, _entry);
        expect(_key('diagnostic_vehicle_27'), findsOneWidget);
        expect(_key('diagnostic_vehicle_17'), findsNothing);
        expect(_key(_retry), findsNothing);
        expect(h.adapter.submissions, hasLength(1));
        expect(h.adapter.assistanceRequests, 0);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test(
    'questions GET renews once and preserves its query; POST 401 does not',
    () async {
      final h = _Harness();
      expect(await h.signIn(), isTrue);
      h.adapter.question401s = 1;
      final q = await h.readQuestionnaire();

      final questions = h.adapter.forPath(
        ApiConfig.diagnosticQuestionsEndpoint,
      );
      expect(questions, hasLength(2));
      expect(
        questions.first.uri.queryParameters,
        questions.last.uri.queryParameters,
      );
      expect(
        questions.first.headers['Authorization'],
        'Bearer fixture-access-1',
      );
      expect(
        questions.last.headers['Authorization'],
        'Bearer fixture-renewed-1',
      );
      expect(h.adapter.forPath(ApiConfig.tokenRefreshEndpoint), hasLength(1));

      h.adapter.onSubmit = (_, _) =>
          _json(401, {'detail': 'Fixture unauthorized.'});
      final draft = DiagnosticDraft(
        q,
        answers: const {'braking_loss': 'yes'},
        description: 'Fictional observation.',
      );
      await expectLater(
        h.diagnostics.submit(draft),
        throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 401)),
      );
      expect(h.adapter.submissions, hasLength(1));
      expect(h.adapter.forPath(ApiConfig.tokenRefreshEndpoint), hasLength(1));
      expect(h.adapter.assistanceRequests, 0);
    },
  );

  test(
    'parser distinguishes validation, conflict and unsupported save claims',
    () async {
      final h = _Harness();
      expect(await h.signIn(), isTrue);
      final q = await h.readQuestionnaire();
      final draft = DiagnosticDraft(
        q,
        answers: const {'braking_loss': 'yes'},
        description: 'Fictional observation.',
      );

      for (final (status, code, editable) in [
        (400, 'invalid_request', true),
        (409, 'invalid_questionnaire', true),
        (409, 'submission_conflict', false),
      ]) {
        h.adapter.onSubmit = (_, _) =>
            _json(status, {'code': code, 'persistence_confirmed': false});
        final reply = await h.diagnostics.submit(draft);
        expect(reply.code, code);
        expect(reply.rejectedBeforeSave, editable);
        expect(reply.persistenceConfirmed, isFalse);
        expect(reply.report, isNull);
      }

      h.adapter.onSubmit = (_, _) => _json(503, {
        'code': 'reference_unavailable',
        'persistence_confirmed': true,
        'issue_report_id': _createdId,
        'replayed': false,
        'preliminary_guidance': _guidance(emergency: true),
      });
      final unsupported = await h.diagnostics.submit(draft);
      expect(unsupported.persistenceConfirmed, isFalse);
      expect(unsupported.confirmedReportId, isNull);
      expect(unsupported.guidance?.severity, 'emergency');

      h.adapter.onSubmit = (_, payload) =>
          _json(201, _saved(payload, returnedVehicleId: 999, emergency: true));
      final wrongVehicle = await h.diagnostics.submit(draft);
      expect(wrongVehicle.persistenceConfirmed, isFalse);
      expect(wrongVehicle.report, isNull);
      expect(wrongVehicle.guidance, isNull);
      expect(h.adapter.submissions, hasLength(5));
    },
  );
}
