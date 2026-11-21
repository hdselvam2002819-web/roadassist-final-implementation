import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/provider_workflow_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/services/phone_dialer.dart';
import 'package:roadassist_mobile/widgets/request_guidance.dart';
import 'package:roadassist_mobile/widgets/breakdown_location_panel.dart';
import 'package:roadassist_mobile/services/api_exception.dart';

class _ProviderService extends ProviderWorkflowService {
  _ProviderService() : super(ApiClient(const TokenStorageService()));

  int offerReads = 0;
  int jobReads = 0;
  int acceptAttempts = 0;
  bool failAcceptance = false;
  ProviderJob? acceptanceResult;
  final rejectedIds = <int>[];
  bool failAssignedRead = false;
  List<ProviderOffer> pendingOffers = [];
  List<ProviderJob> assigned = [];
  Completer<List<ProviderOffer>>? pendingOfferRead;

  @override
  Future<ProviderBusiness?> profile() async => const ProviderBusiness(
    id: 1,
    name: 'RoadAssist Test Garage',
    type: 'garage',
    contactNumber: '0700000000',
    address: 'Test Road',
    area: 'Test area',
    description: '',
    serviceRadiusKm: 15,
    latitude: 6.9,
    longitude: 79.9,
    isAvailable: true,
    isVerified: true,
    isActive: true,
  );

  @override
  Future<List<ProviderCapabilityInfo>> listCapabilities() async => [];

  @override
  Future<List<ProviderOffer>> incomingOffers() async {
    offerReads++;
    final pending = pendingOfferRead;
    return pending == null ? pendingOffers : await pending.future;
  }

  @override
  Future<List<ProviderJob>> assignedJobs() async {
    jobReads++;
    if (failAssignedRead) {
      throw const ApiException('Fictional assigned-jobs GET failure.');
    }
    return assigned;
  }

  @override
  Future<ProviderJob> acceptOffer(int matchId) async {
    acceptAttempts++;
    if (failAcceptance) {
      throw const ApiException('The accept request was not confirmed.');
    }
    final job = acceptanceResult!;
    pendingOffers = [
      for (final offer in pendingOffers)
        if (offer.matchId != matchId) offer,
    ];
    assigned = [...assigned, job];
    return job;
  }

  @override
  Future<void> rejectOffer(int matchId) async {
    rejectedIds.add(matchId);
    pendingOffers = [
      for (final offer in pendingOffers)
        if (offer.matchId != matchId) offer,
    ];
    // Simulate an independent read failure after a confirmed decline.
    failAssignedRead = true;
  }
}

// The same request is initially a privacy-preserving offer, then becomes an
// assigned job with Driver contact details after the server confirms accept.
const _acceptNavigationOffer = ProviderOffer(
  matchId: 42,
  distanceKm: '1.2',
  matchReason: 'Garage matches this test request.',
  job: ProviderJob(
    id: 73,
    status: 'matched',
    statusLabel: 'Matched',
    vehicle: 'Toyota Corolla',
    vehicleType: 'car',
    category: 'Starting and battery',
    issueDescription: 'Battery seems flat',
    recommendedAction: 'Inspect safely.',
    safetyWarning: 'Stop in a safe place.',
    urgency: 'High',
    assistanceType: 'assessment',
    placeLabel: null,
    breakdownAddress: '',
    latitude: null,
    longitude: null,
    driverNotes: '',
    driverName: null,
    driverPhone: null,
    providerNotes: '',
    finalCharge: null,
    chargeRevision: 0,
    workSummary: '',
  ),
);

const _acceptedNavigationJob = ProviderJob(
  id: 73,
  status: 'accepted',
  statusLabel: 'Accepted',
  vehicle: 'Toyota Corolla',
  vehicleType: 'car',
  category: 'Starting and battery',
  issueDescription: 'Battery seems flat',
  recommendedAction: 'Inspect safely.',
  safetyWarning: 'Stop in a safe place.',
  urgency: 'High',
  assistanceType: 'assessment',
  placeLabel: 'Test roadside position',
  breakdownAddress: 'Test landmark',
  latitude: 6.914,
  longitude: 79.965,
  driverNotes: '',
  driverName: 'Test Driver',
  driverPhone: '0770000000',
  providerNotes: '',
  finalCharge: null,
  chargeRevision: 0,
  workSummary: '',
);

void main() {
  test('Dialer sanitizes numbers and rejects unsafe URI targets', () {
    expect(normalizeDialablePhoneNumber('077 000-0000'), '0770000000');
    expect(normalizeDialablePhoneNumber('+94 (77) 000 0000'), '+94770000000');
    expect(normalizeDialablePhoneNumber(''), isNull);
    expect(normalizeDialablePhoneNumber('tel:0770000000'), isNull);
    expect(normalizeDialablePhoneNumber('*#21#'), isNull);
    expect(normalizeDialablePhoneNumber('0770000000\nhttp://evil'), isNull);
  });

  testWidgets('Confirmed accept opens Jobs Active and selects its tab', (
    tester,
  ) async {
    final service = _ProviderService()
      ..pendingOffers = [_acceptNavigationOffer]
      ..acceptanceResult = _acceptedNavigationJob;
    var parentTab = 1;
    final navigationCalls = <int>[];

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setParent) => Scaffold(
            body: SingleChildScrollView(
              child: ProviderHomeScreen(
                username: 'test-garage',
                service: service,
                isSessionCurrent: () => true,
                selectedTab: parentTab,
                onSelectTab: (tab) {
                  navigationCalls.add(tab);
                  setParent(() => parentTab = tab);
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final accept = find.byKey(const Key('provider_accept_offer_42'));
    expect(accept, findsOneWidget);
    await tester.ensureVisible(accept);
    await tester.tap(accept);
    await tester.pumpAndSettle();

    final confirm = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(FilledButton, 'Accept job'),
    );
    expect(confirm, findsOneWidget);
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    expect(service.acceptAttempts, 1);
    expect(parentTab, 1);
    expect(navigationCalls, [1]);
    final tabBar = find.byKey(const Key('provider_jobs_tab_bar'));
    expect(tabBar, findsOneWidget);
    expect(DefaultTabController.of(tester.element(tabBar)).index, 1);
    expect(find.text('Active (1)'), findsOneWidget);
    expect(find.byKey(const Key('provider_job_toggle_details_73')), findsOneWidget);
    expect(find.byKey(const Key('provider_accept_offer_42')), findsNothing);
  });

  testWidgets('Failed accept stays in Jobs New and does not navigate', (
    tester,
  ) async {
    final service = _ProviderService()
      ..pendingOffers = [_acceptNavigationOffer]
      ..failAcceptance = true;
    final navigationCalls = <int>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProviderHomeScreen(
              username: 'test-garage',
              service: service,
              isSessionCurrent: () => true,
              selectedTab: 1,
              onSelectTab: navigationCalls.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final accept = find.byKey(const Key('provider_accept_offer_42'));
    await tester.ensureVisible(accept);
    await tester.tap(accept);
    await tester.pumpAndSettle();
    final confirm = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(FilledButton, 'Accept job'),
    );
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    expect(service.acceptAttempts, 1);
    expect(navigationCalls, isEmpty);
    final tabBar = find.byKey(const Key('provider_jobs_tab_bar'));
    expect(DefaultTabController.of(tester.element(tabBar)).index, 0);
    expect(find.text('New (1)'), findsOneWidget);
    expect(find.byKey(const Key('provider_job_toggle_details_73')), findsNothing);
  });

  testWidgets('Failed initial garage read retries without Refresh button', (
    tester,
  ) async {
    final service = _ProviderService()..failAssignedRead = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProviderHomeScreen(
              username: 'test-garage',
              service: service,
              isSessionCurrent: () => true,
              selectedTab: 1,
              onSelectTab: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('provider_refresh_button')), findsNothing);
    expect(find.textContaining('try again automatically'), findsOneWidget);

    service.failAssignedRead = false;
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(service.jobReads, greaterThanOrEqualTo(2));
    expect(find.text('New (0)'), findsOneWidget);
    expect(find.byKey(const Key('provider_refresh_button')), findsNothing);
  });

  testWidgets('New garage offers appear after foreground automatic refresh', (
    tester,
  ) async {
    final service = _ProviderService();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProviderHomeScreen(
              username: 'test-garage',
              service: service,
              isSessionCurrent: () => true,
              selectedTab: 1,
              onSelectTab: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(service.offerReads, 1);
    expect(find.byKey(const Key('provider_refresh_button')), findsNothing);
    expect(find.text('New (0)'), findsOneWidget);
    service.pendingOffers = [
      const ProviderOffer(
        matchId: 42,
        distanceKm: '0.5',
        matchReason: 'Matched declared battery assistance within range.',
        job: ProviderJob(
          id: 8,
          status: 'matched',
          statusLabel: 'Matched',
          vehicle: 'Toyota Corolla',
          vehicleType: 'motorcycle',
          category: 'Starting and battery',
          issueDescription: 'Car will not start',
          recommendedAction: 'Inspect the battery.',
          safetyWarning: 'Do not drive until assessed.',
          assessmentMode: 'structured',
          preliminaryAssessment: 'Possible low-voltage starting problem.',
          urgency: 'High',
          assistanceType: 'assessment',
          placeLabel: 'Private test location',
          breakdownAddress: 'Private test landmark',
          latitude: 6.9,
          longitude: 79.9,
          driverNotes: 'Private test directions',
          driverName: null,
          driverPhone: null,
          providerNotes: '',
          finalCharge: null,
          chargeRevision: 0,
          workSummary: '',
        ),
      ),
    ];
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(service.offerReads, greaterThanOrEqualTo(2));
    expect(find.text('New (1)'), findsOneWidget);
    expect(find.byKey(const Key('provider_accept_offer_42')), findsOneWidget);
    final offerVehicleIcon =
        find.byKey(const Key('provider_offer_vehicle_icon_42'));
    expect(offerVehicleIcon, findsOneWidget);
    expect(find.descendant(
      of: offerVehicleIcon,
      matching: find.byIcon(Icons.two_wheeler_outlined),
    ), findsOneWidget);
    expect(find.byKey(const Key('provider_job_open_map_8')), findsNothing);
    expect(find.byKey(const Key('provider_call_driver_8')), findsNothing);
    expect(
      find.byKey(const Key('provider_offer_toggle_details_42')),
      findsOneWidget,
    );

    // Expand the offer without accepting it.
    final toggle = find.byKey(const Key('provider_offer_toggle_details_42'));

    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    // Private location and notes must remain hidden.
    expect(find.textContaining('Private test location'), findsNothing);
    expect(find.textContaining('Private test landmark'), findsNothing);
    expect(find.textContaining('Private test directions'), findsNothing);

    expect(
      find.textContaining(
        'Exact breakdown location and Driver contact details',
      ),
      findsOneWidget,
    );

    expect(find.byKey(const Key('provider_job_open_map_8')), findsNothing);

    // Show one readable preliminary result, not the internal matching audit.
    expect(find.text('Why this offer matches'), findsNothing);
    expect(find.text('Suggested next steps'), findsNothing);
    expect(find.text('Possible low-voltage starting problem.'), findsOneWidget);
    expect(find.textContaining('not a confirmed mechanical'), findsOneWidget);
    final guidance = tester
        .widgetList<RequestGuidance>(find.byType(RequestGuidance))
        .toList();
    expect(guidance, hasLength(1));
    expect(guidance.single.safety, isTrue);
    expect(guidance.single.fullText, contains('Inspect the battery.'));
    expect(guidance.single.fullText, contains('Do not drive until assessed.'));

    // Simulate the server removing an expired or closed offer.
    service.pendingOffers = [];

    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    expect(find.text('New (0)'), findsOneWidget);
    expect(find.byKey(const Key('provider_accept_offer_42')), findsNothing);
    expect(
      find.byKey(const Key('provider_offer_toggle_details_42')),
      findsNothing,
    );
  });

  testWidgets(
    'Assigned jobs have independent details toggle and accepted-only map',
    (tester) async {
      final service = _ProviderService();
      service.assigned = [
        const ProviderJob(
          id: 73,
          status: 'accepted',
          statusLabel: 'Accepted',
          vehicle: 'Toyota Corolla',
          vehicleType: 'car',
          category: 'Starting and battery',
          issueDescription: 'Car will not start',
          recommendedAction: 'Inspect the battery. Ask for recovery if needed.',
          safetyWarning: 'Do not drive until assessed.',
          urgency: 'High',
          assistanceType: 'assessment',
          placeLabel: 'Test roadside location',
          breakdownAddress: 'Test landmark',
          latitude: 6.914,
          longitude: 79.965,
          driverNotes: 'Please bring a battery tester.',
          driverName: 'Test Driver',
          driverPhone: '0770000000',
          providerNotes: '',
          finalCharge: null,
          chargeRevision: 0,
          workSummary: '',
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProviderHomeScreen(
                username: 'test-garage',
                service: service,
                isSessionCurrent: () => true,
                selectedTab: 1,
                onSelectTab: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Active (1)'));
      await tester.pumpAndSettle();

      final toggle = find.byKey(const Key('provider_job_toggle_details_73'));
      final map = find.byKey(const Key('provider_job_open_map_73'));
      final guidance = find.byType(RequestGuidance);
      expect(toggle, findsOneWidget);
      expect(map, findsOneWidget);
      expect(find.text('Test Driver'), findsOneWidget);
      expect(find.text('0770000000'), findsOneWidget);
      expect(find.byKey(const Key('provider_call_driver_73')), findsOneWidget);
      // Main card keeps a prominent safety warning and full text is
      // accessible under Show details, before the progression action.
      expect(guidance, findsNothing);
      expect(
        find.textContaining('Review safety guidance in Show details'),
        findsOneWidget,
      );
      expect(find.byType(BreakdownLocationPanel), findsOneWidget);
      expect(find.text('Urgency'), findsOneWidget);

      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      // The card's Show details control reveals both guidance sections.
      // Short guidance may be shown in full without an additional internal
      // expansion control, so do not require the optional expansionKey.
      expect(guidance, findsNWidgets(2));
      expect(find.text('Test roadside location'), findsOneWidget);
      expect(find.textContaining('Test landmark'), findsOneWidget);
      expect(find.text('Please bring a battery tester.'), findsOneWidget);
      final guidanceTexts = tester
          .widgetList<RequestGuidance>(guidance)
          .map((widget) => widget.fullText)
          .toList();
      expect(
        guidanceTexts,
        containsAll(<String>[
          'Inspect the battery. Ask for recovery if needed.',
          'Do not drive until assessed.',
        ]),
      );

      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(guidance, findsNothing);
      expect(find.textContaining('Review safety guidance in Show details'),
          findsOneWidget);
      expect(find.byKey(const Key('provider_advance_job_73')), findsOneWidget);
      final jobVehicleIcon = find.byKey(const Key('provider_job_vehicle_icon_73'));
      expect(jobVehicleIcon, findsOneWidget);
      expect(find.descendant(
        of: jobVehicleIcon,
        matching: find.byIcon(Icons.directions_car_outlined),
      ), findsOneWidget);
      // The contact shortcut stays in the collapsed job summary.
      expect(find.byKey(const Key('provider_call_driver_73')), findsOneWidget);
      expect(map, findsOneWidget);
    },
  );

  testWidgets('Service-confirmed Provider job is labelled Payment pending', (
    tester,
  ) async {
    final service = _ProviderService();
    service.assigned = [
      const ProviderJob(
        id: 74,
        status: 'completed',
        statusLabel: 'Completed',
        paymentStatus: 'pending',
        vehicle: 'Toyota Corolla',
        category: 'Starting and battery',
        issueDescription: 'Car will not start',
        recommendedAction: 'Inspect the battery.',
        safetyWarning: 'Do not drive until assessed.',
        urgency: 'High',
        assistanceType: 'assessment',
        placeLabel: 'Test roadside location',
        breakdownAddress: 'Test landmark',
        latitude: 6.914,
        longitude: 79.965,
        driverNotes: '',
        driverName: 'Test Driver',
        driverPhone: '0770000000',
        providerNotes: '',
        finalCharge: '2000.00',
        chargeRevision: 3,
        workSummary: 'Changed the battery',
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProviderHomeScreen(
              username: 'test-garage',
              service: service,
              isSessionCurrent: () => true,
              selectedTab: 1,
              onSelectTab: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done (1)'));
    await tester.pumpAndSettle();

    expect(find.text('Completed job'), findsOneWidget);
    final badge = find.byKey(const Key('provider_job_status_badge_74'));
    expect(badge, findsOneWidget);
    expect(
      find.descendant(of: badge, matching: find.text('Payment pending')),
      findsOneWidget,
    );
    expect(find.textContaining('still pending verification'), findsOneWidget);
    expect(find.byKey(const Key('provider_call_driver_74')), findsOneWidget);
  });

  for (final payment in ['pending', 'paid']) {
    testWidgets('Completed $payment retains mechanic in Show details without location link',
        (tester) async {
      final service = _ProviderService()
        ..assigned = [
          ProviderJob(
            id: 75,
            status: 'completed',
            statusLabel: 'Completed',
            paymentStatus: payment,
            vehicle: 'Toyota Corolla',
            category: 'Starting and battery',
            issueDescription: 'Car will not start',
            recommendedAction: 'Inspect the battery.',
            safetyWarning: 'Do not drive until assessed.',
            urgency: 'High',
            assistanceType: 'assessment',
            placeLabel: 'Test roadside location',
            breakdownAddress: 'Test landmark',
            latitude: 6.914,
            longitude: 79.965,
            driverNotes: '',
            driverName: 'Test Driver',
            driverPhone: '0770000000',
            providerNotes: '',
            finalCharge: '2000.00',
            chargeRevision: 3,
            workSummary: 'Changed the battery',
            assignedMechanic: const AssignedMechanicDetails(
              name: 'Fictional Completed Mechanic',
              phone: '0771234567',
              liveLocationUrl: 'https://maps.app.goo.gl/DoNotShow456',
            ),
          ),
        ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProviderHomeScreen(
                username: 'test-garage',
                service: service,
                isSessionCurrent: () => true,
                selectedTab: 1,
                onSelectTab: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Fictional Completed Mechanic'), findsNothing);
      final showDetails = find.byKey(const Key('provider_job_toggle_details_75'));
      await tester.ensureVisible(showDetails);
      await tester.tap(showDetails);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provider_completed_mechanic_name_75')),
          findsOneWidget);
      expect(find.byKey(const Key('provider_completed_mechanic_phone_75')),
          findsOneWidget);
      expect(find.byKey(const Key('provider_completed_call_mechanic_75')),
          findsOneWidget);
      expect(find.byKey(const Key('provider_edit_mechanic_75')), findsNothing);
      expect(find.textContaining('https://maps.app.goo.gl'), findsNothing);
      expect(find.text('Google Maps sharing link saved'), findsNothing);
    });
  }

  test('Pending offers discard private breakdown location and notes', () {
    final job = ProviderJob.fromJson({
      'id': 7,
      'status': 'matched',
      'vehicle': {'make': 'Toyota', 'model': 'Corolla'},
      'issue_report': {
        'description': 'Fictional starting problem',
        'recommended_action': 'Wait safely for assistance.',
        'safety_warning': 'Stay clear of moving traffic.',
      },
      'breakdown_latitude': '6.900000',
      'breakdown_longitude': '79.900000',
      'breakdown_place_label': 'Private selected place',
      'breakdown_address': 'Private landmark',
      'driver_notes': 'Private directions',
    });

    expect(job.latitude, isNull);
    expect(job.longitude, isNull);
    expect(job.placeLabel, isNull);
    expect(job.breakdownAddress, isEmpty);
    expect(job.driverNotes, isEmpty);
    expect(job.place, contains('after acceptance'));
  });

  test('Accepted job requires usable breakdown coordinates', () {
    expect(
      () => ProviderJob.fromJson({
        'id': 7,
        'status': 'accepted',
        'vehicle': {'make': 'Toyota', 'model': 'Corolla'},
        'issue_report': {},
        'driver': {'username': 'Fictional Driver'},
      }, assigned: true),
      throwsA(isA<ApiException>()),
    );
  });

  testWidgets(
    'Provider refresh pauses in background and avoids overlapping reads',
    (tester) async {
      final service = _ProviderService();
      var current = true;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProviderHomeScreen(
                username: 'Fictional garage',
                service: service,
                isSessionCurrent: () => current,
                selectedTab: 1,
                onSelectTab: (_) {},
              ),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      final before = service.offerReads;

      // Background mode must not poll for offers.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

      await tester.pump(const Duration(seconds: 30));
      expect(service.offerReads, before);

      // Simulate a slow network response after resuming.
      final gate = Completer<List<ProviderOffer>>();

      addTearDown(() {
        if (!gate.isCompleted) gate.complete([]);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });

      service.pendingOfferRead = gate;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      for (var i = 0; i < 30 && service.offerReads == before; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }

      expect(service.offerReads, before + 1);

      // Even after several intervals, the pending read must
      // not cause more simultaneous requests.
      await tester.pump(const Duration(seconds: 45));
      expect(service.offerReads, before + 1);

      // Disposing the old account must prevent late UI updates.
      current = false;
      await tester.pumpWidget(const SizedBox.shrink());

      gate.complete([]);
      await tester.pump();

      final disposedCalls = service.offerReads;

      await tester.pump(const Duration(seconds: 30));
      expect(service.offerReads, disposedCalls);
      expect(tester.takeException(), isNull);
    },
  );
  test('Provider parser distinguishes skipped and evaluated reports', () {
    final job = ProviderJob.fromJson({
      'id': 88,
      'status': 'matched',
      'vehicle': {'make': 'Toyota', 'model': 'Corolla'},
      'issue_report': {
        'description': 'Fictional incident.',
        'assessment_mode': 'structured',
        'preliminary_assessment': 'Possible battery issue.',
        'recommended_action': 'Do not crank repeatedly.',
        'safety_warning': 'Remain clear of traffic.',
      },
    });
    expect(job.assessmentMode, 'structured');
    expect(job.preliminaryAssessment, 'Possible battery issue.');
    expect(job.recommendedAction, 'Do not crank repeatedly.');
    expect(job.latitude, isNull);

    final skipped = ProviderJob.fromJson({
      'id': 89,
      'status': 'matched',
      'vehicle': {'make': 'Toyota'},
      'issue_report': {
        'assessment_mode': 'skipped',
        'preliminary_assessment': null,
        'safety_warning': 'Do not drive before assessment.',
      },
    });
    expect(skipped.assessmentMode, 'skipped');
    expect(skipped.preliminaryAssessment, isEmpty);
  });

  testWidgets('Confirmed decline disappears if reconciliation GET fails', (
    tester,
  ) async {
    final service = _ProviderService();
    service.pendingOffers = [
      ProviderOffer(
        matchId: 42,
        distanceKm: '0.5',
        matchReason: 'Audit reason retained internally.',
        job: ProviderJob.fromJson({
          'id': 8,
          'status': 'matched',
          'vehicle': {'make': 'Toyota', 'model': 'Corolla'},
          'issue_report': {
            'description': 'Fictional incident.',
            'assessment_mode': 'skipped',
            'preliminary_assessment': null,
            'recommended_action': 'Do not test the vehicle.',
            'safety_warning': 'Stay clear of traffic.',
          },
          'assistance_type': 'assessment',
        }),
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProviderHomeScreen(
              username: 'Fictional garage',
              service: service,
              isSessionCurrent: () => true,
              selectedTab: 1,
              onSelectTab: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('No preliminary assessment was completed'),
      findsOneWidget,
    );
    final guidance = tester
        .widgetList<RequestGuidance>(find.byType(RequestGuidance))
        .toList();
    expect(guidance.single.fullText, contains('Do not test the vehicle.'));
    expect(guidance.single.fullText, contains('Stay clear of traffic.'));

    final decline = find.byKey(const Key('provider_reject_offer_42'));
    await tester.ensureVisible(decline);
    await tester.tap(decline);
    await tester.pumpAndSettle();
    final confirm = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(FilledButton, 'Decline offer'),
    );
    expect(confirm, findsOneWidget);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(service.rejectedIds, [42]);
    expect(find.byKey(const Key('provider_accept_offer_42')), findsNothing);
    expect(find.byKey(const Key('provider_reject_offer_42')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
