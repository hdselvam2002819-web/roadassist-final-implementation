import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/services/api_client.dart';
import 'package:roadassist_mobile/services/provider_workflow_service.dart';
import 'package:roadassist_mobile/services/token_storage_service.dart';
import 'package:roadassist_mobile/services/phone_dialer.dart';
import 'package:roadassist_mobile/widgets/request_guidance.dart';

class _ProviderService extends ProviderWorkflowService {
  _ProviderService() : super(ApiClient(const TokenStorageService()));

  int offerReads = 0;
  int jobReads = 0;
  List<ProviderOffer> pendingOffers = [];
  List<ProviderJob> assigned = [];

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
    return pendingOffers;
  }

  @override
  Future<List<ProviderJob>> assignedJobs() async {
    jobReads++;
    return assigned;
  }
}

void main() {
  test('Dialer sanitizes numbers and rejects unsafe URI targets', () {
    expect(normalizeDialablePhoneNumber('077 000-0000'), '0770000000');
    expect(normalizeDialablePhoneNumber('+94 (77) 000 0000'), '+94770000000');
    expect(normalizeDialablePhoneNumber(''), isNull);
    expect(normalizeDialablePhoneNumber('tel:0770000000'), isNull);
    expect(normalizeDialablePhoneNumber('*#21#'), isNull);
    expect(normalizeDialablePhoneNumber('0770000000\nhttp://evil'), isNull);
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
          category: 'Starting and battery',
          issueDescription: 'Car will not start',
          recommendedAction: 'Inspect the battery.',
          safetyWarning: 'Do not drive until assessed.',
          urgency: 'High',
          assistanceType: 'assessment',
          placeLabel: 'Test location',
          breakdownAddress: '',
          latitude: 6.9,
          longitude: 79.9,
          driverNotes: '',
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
    expect(find.byKey(const Key('provider_job_open_map_8')), findsNothing);
    expect(find.byKey(const Key('provider_call_driver_8')), findsNothing);
    expect(
      find.byKey(const Key('provider_offer_toggle_details_42')),
      findsOneWidget,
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
          driverNotes: '',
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
      expect(guidance, findsNothing);

      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      // The card's Show details control reveals both guidance sections.
      // Short guidance may be shown in full without an additional internal
      // expansion control, so do not require the optional expansionKey.
      expect(guidance, findsNWidgets(2));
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
      expect(find.byKey(const Key('provider_advance_job_73')), findsOneWidget);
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

    expect(find.text('Assigned job · Payment pending'), findsOneWidget);
    expect(find.textContaining('Payment is pending'), findsOneWidget);
    expect(find.byKey(const Key('provider_call_driver_74')), findsOneWidget);
  });
}
