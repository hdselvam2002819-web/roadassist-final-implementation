import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/driver/driver_assistance_flow.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/assistance_service.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';

class _Location extends DriverLocationService {
  int reads = 0;

  @override
  Future<DriverLocationResult> detectAfterUserAction() async {
    reads++;
    return DriverLocationResult(
      DriverLocationStatus.found,
      fix: DriverLocationFix(
        latitude: 6.914,
        longitude: 79.965,
        accuracyMeters: 12,
        recordedAt: DateTime.utc(2026, 11, 11),
        precision: DriverLocationPrecision.precise,
      ),
    );
  }
}

class _Service extends AssistanceService {
  _Service() : super(ApiClient(const TokenStorageService()));

  final skipDrafts = <SkippedReportDraft>[];
  final attempts = <AssistanceRequestAttempt>[];
  int lookups = 0;
  bool uncertain = false;

  @override
  Future<AssistanceEligibility> checkEligibility() async =>
      AssistanceEligibility.eligible;

  @override
  Future<void> checkSubmissionSession() async {}

  @override
  Future<SkipSaveResult> saveSkippedReport(SkippedReportDraft draft) async {
    skipDrafts.add(draft);
    return (
      state: SkipSaveState.saved,
      report: (id: 91, replayed: false),
      confirmedReportId: 91,
    );
  }

  @override
  Future<AssistanceSendResult> createAssistance(
    AssistanceRequestAttempt attempt,
  ) async {
    attempts.add(attempt);
    if (uncertain) {
      return (
        state: AssistanceSendState.uncertain,
        request: null,
        matchCount: null,
      );
    }
    return (
      state: AssistanceSendState.created,
      request: (
        id: 28,
        vehicleId: attempt.vehicleId,
        issueReportId: attempt.issueReportId,
        status: 'matched',
        assistanceType: attempt.assistanceType,
        latitude: attempt.latitude,
        longitude: attempt.longitude,
        address: attempt.breakdownAddress,
      ),
      matchCount: 1,
    );
  }

  @override
  Future<DriverAssistanceRequest?> findCreatedAssistance(
    AssistanceRequestAttempt attempt,
  ) async {
    lookups++;
    return null;
  }
}

class _Harness {
  final service = _Service();
  final location = _Location();
  final flowKey = GlobalKey<DriverAssistanceFlowState>();
  int backToReport = 0;
  int backHome = 0;
  int requestOpens = 0;
  int newReports = 0;
  bool current = true;

  Future<void> mount(
    WidgetTester tester, {
    int? savedReportId,
    bool visible = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: DriverAssistanceFlow(
              key: flowKey,
              vehicleId: 17,
              categoryCode: 'starting_battery',
              vehicleLabel: 'TEST-17 — Toyota Aqua',
              categoryLabel: 'Starting and battery',
              locationService: location,
              assistanceService: service,
              isSessionCurrent: () => current,
              onReturnToReport: () => backToReport++,
              onReturnHome: () => backHome++,
              onOpenMyRequests: () => requestOpens++,
              onStartNewReport: () => newReports++,
              knownIssueReportId: savedReportId,
              visible: visible,
              tileLayerOverride: const ColoredBox(color: Color(0xFFEEEEEE)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> prepare(WidgetTester tester, {bool enterProblem = true}) async {
    await _tap(tester, 'breakdown_detect_button');
    await _tap(tester, 'breakdown_confirm_location');
    if (enterProblem) {
      await tester.enterText(
        find.byKey(const Key('assistance_problem_description')),
        'Engine stopped near the bridge.',
      );
    }
    await tester.enterText(
      find.byKey(const Key('assistance_breakdown_address')),
      'Near the bridge on Main Road',
    );
    await _tap(tester, 'assistance_review_button');
    await _tap(tester, 'assistance_location_acknowledgement');
    await _tap(tester, 'assistance_confirm_details');
  }
}

Future<void> _tap(WidgetTester tester, String id) async {
  final target = find.byKey(Key(id));
  expect(target, findsOneWidget);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Success navigation preserves the submitted flow and UUID', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.prepare(tester);
    await _tap(tester, 'assistance_send_request');

    final originalState = h.flowKey.currentState;
    final originalDraft = h.service.skipDrafts.single;
    final originalUuid = originalDraft.submissionId;
    final originalAttempt = h.service.attempts.single;

    await _tap(tester, 'assistance_go_to_my_requests');

    expect(h.requestOpens, 1);
    expect(h.backHome, 0);
    expect(h.flowKey.currentState, same(originalState));
    expect(h.service.skipDrafts, hasLength(1));
    expect(h.service.skipDrafts.single, same(originalDraft));
    expect(h.service.skipDrafts.single.submissionId, originalUuid);
    expect(h.service.attempts, hasLength(1));
    expect(h.service.attempts.single, same(originalAttempt));
    expect(h.service.lookups, 0);
  });

  testWidgets('Direct path sends nothing before final Send', (tester) async {
    final h = _Harness();
    await h.mount(tester);
    expect(h.location.reads, 0);
    expect(h.service.skipDrafts, isEmpty);
    expect(h.service.attempts, isEmpty);
    await h.prepare(tester);
    expect(find.byKey(const Key('assistance_send_request')), findsOneWidget);
    expect(h.service.skipDrafts, isEmpty);
    expect(h.service.attempts, isEmpty);
    await _tap(tester, 'assistance_send_request');
    expect(h.service.skipDrafts, hasLength(1));
    expect(h.service.attempts, hasLength(1));
    expect(h.service.attempts.single.issueReportId, 91);
    expect(h.service.attempts.single.latitude, 6.914);
    expect(find.byKey(const Key('assistance_request_created')), findsOneWidget);
  });

  testWidgets('Saved guidance reuses its report without skip POST', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester, savedReportId: 73);
    await h.prepare(tester, enterProblem: false);
    await _tap(tester, 'assistance_send_request');
    expect(h.service.skipDrafts, isEmpty);
    expect(h.service.attempts, hasLength(1));
    expect(h.service.attempts.single.issueReportId, 73);
  });

  testWidgets('Edit before Send keeps confirmed GPS and entered details', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.prepare(tester);
    await _tap(tester, 'assistance_leave_submission');
    expect(find.byKey(const Key('assistance_confirm_details')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const Key('assistance_confirm_details')),
          )
          .onPressed,
      isNull,
    );
    await _tap(tester, 'assistance_edit_details');
    final address = tester
        .widget<TextField>(
          find.byKey(const Key('assistance_breakdown_address')),
        )
        .controller!
        .text;
    expect(address, 'Near the bridge on Main Road');
    expect(h.location.reads, 1);
    expect(h.service.attempts, isEmpty);
  });

  testWidgets('Android-style Back delegates to current form step', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    h.flowKey.currentState!.handleBack();
    await tester.pumpAndSettle();
    expect(h.backToReport, 1);
  });

  testWidgets('Uncertain POST never creates a second attempt', (tester) async {
    final h = _Harness();
    h.service.uncertain = true;
    await h.mount(tester, savedReportId: 73);
    await h.prepare(tester, enterProblem: false);
    await _tap(tester, 'assistance_send_request');
    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(h.service.attempts, hasLength(1));
    h.flowKey.currentState!.handleBack(); // Must not return to editable form.
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('assistance_request_uncertain')),
      findsOneWidget,
    );
    expect(h.backHome, 0);
    await _tap(tester, 'assistance_check_requests');
    expect(h.service.lookups, 1);
    expect(h.service.attempts, hasLength(1));
  });
  testWidgets('Confirmed flow checks eligibility when reopened from Home', (
    tester,
  ) async {
    final h = _Harness();
    await h.mount(tester);
    await h.prepare(tester);
    await _tap(tester, 'assistance_send_request');
    expect(find.byKey(const Key('assistance_start_new_report')), findsNothing);
    await h.mount(tester, visible: false);
    await h.mount(tester, visible: true);
    expect(h.newReports, 1);
    expect(h.service.attempts, hasLength(1));
    expect(h.service.skipDrafts, hasLength(1));
  });
}
