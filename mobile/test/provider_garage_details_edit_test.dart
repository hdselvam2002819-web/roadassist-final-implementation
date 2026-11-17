import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/services/provider_workflow_service.dart';

// Independent, in-memory fake: no network calls or real database writes.
class _FakeProviderService implements ProviderWorkflowService {
  ProviderBusiness business = const ProviderBusiness(
    id: 6,
    name: 'RoadAssist Demo Garage',
    type: 'garage',
    contactNumber: '0700000000',
    address: 'Test Street (fictional), Malabe',
    area: 'Malabe',
    description: 'Test garage',
    serviceRadiusKm: 15,
    latitude: 6.853274,
    longitude: 80.032509,
    locationLabel: 'Near Pizza Hut, Malabe',
    isAvailable: false,
    isVerified: false,
    isActive: true,
  );
  int updates = 0;

  @override
  Future<ProviderBusiness?> profile() async => business;

  @override
  Future<List<ProviderCapabilityInfo>> listCapabilities() async => [];

  @override
  Future<List<ProviderOffer>> incomingOffers() async => [];

  @override
  Future<List<ProviderJob>> assignedJobs() async => [];

  @override
  Future<List<ProviderCategory>> listCategories() async => [];

  @override
  Future<ProviderBusiness> updateProfile({
    required String businessName,
    required String contactNumber,
    required String address,
    required String area,
    required int radiusKm,
    required String description,
  }) async {
    updates++;
    business = ProviderBusiness(
      id: business.id,
      name: businessName,
      type: business.type,
      contactNumber: contactNumber,
      address: address,
      area: area,
      description: description,
      serviceRadiusKm: radiusKm,
      latitude: business.latitude,
      longitude: business.longitude,
      locationLabel: business.locationLabel,
      isAvailable: business.isAvailable,
      isVerified: business.isVerified,
      isActive: business.isActive,
    );
    return business;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _host(WidgetTester tester, _FakeProviderService service) async {
  tester.view.physicalSize = const Size(1000, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProviderHomeScreen(
            username: 'Phase5b_provider1',
            service: service,
            selectedTab: 2,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'Saved map landmark is prominent, coordinates are separately labelled',
    (tester) async {
      final service = _FakeProviderService();
      await _host(tester, service);
      expect(
        find.byKey(const Key('provider_saved_location_label')),
        findsOneWidget,
      );
      expect(find.text('Near Pizza Hut, Malabe'), findsOneWidget);
      expect(
        find.byKey(const Key('provider_saved_location_coordinates')),
        findsOneWidget,
      );
      expect(find.textContaining('GPS: 6.853274, 80.032509'), findsOneWidget);
    },
  );

  testWidgets('Garage detail editor pre-fills and cancels without PATCH', (
    tester,
  ) async {
    final service = _FakeProviderService();
    await _host(tester, service);
    final edit = find.byKey(const Key('provider_edit_business_details_button'));
    await tester.ensureVisible(edit);
    await tester.tap(edit);
    await tester.pump();
    expect(
      find.byKey(const Key('provider_save_business_changes_button')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextFormField>(find.byType(TextFormField).first)
          .controller!
          .text,
      'RoadAssist Demo Garage',
    );
    final cancel = find.byKey(
      const Key('provider_cancel_business_edit_button'),
    );
    await tester.ensureVisible(cancel);
    await tester.tap(cancel);
    await tester.pump();
    expect(service.updates, 0);
    expect(
      find.byKey(const Key('provider_edit_business_details_button')),
      findsOneWidget,
    );
  });

  testWidgets(
    'Business details PATCH leaves saved pin and landmark unchanged',
    (tester) async {
      final service = _FakeProviderService();
      await _host(tester, service);
      final edit = find.byKey(
        const Key('provider_edit_business_details_button'),
      );
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pump();
      await tester.enterText(
        find.byType(TextFormField).first,
        'RoadAssist Updated Garage',
      );
      final save = find.byKey(
        const Key('provider_save_business_changes_button'),
      );
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('Save garage details?'), findsOneWidget);
      await tester.tap(find.text('Save changes'));
      await tester.pumpAndSettle();
      expect(service.updates, 1);
      expect(service.business.name, 'RoadAssist Updated Garage');
      expect(service.business.latitude, 6.853274);
      expect(service.business.longitude, 80.032509);
      expect(service.business.locationLabel, 'Near Pizza Hut, Malabe');
    },
  );
}
