import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/provider_workflow_service.dart';

const _makes = [
  ProviderOption(value: 'toyota', label: 'Toyota'),
  ProviderOption(value: 'honda', label: 'Honda'),
  ProviderOption(value: 'suzuki', label: 'Suzuki'),
];
const _types = [
  ProviderOption(value: 'car', label: 'Car'),
  ProviderOption(value: 'motorcycle', label: 'Motorcycle'),
  ProviderOption(value: 'van', label: 'Van'),
  ProviderOption(value: 'suv', label: 'SUV'),
  ProviderOption(value: 'truck', label: 'Truck'),
  ProviderOption(value: 'other', label: 'Other'),
];
const _fuels = [
  ProviderOption(value: 'petrol', label: 'Petrol'),
  ProviderOption(value: 'diesel', label: 'Diesel'),
  ProviderOption(value: 'hybrid', label: 'Hybrid'),
  ProviderOption(value: 'electric', label: 'Electric'),
];

const _readinessApproved = ProviderGarageReadiness(
  businessDetailsComplete: true,
  capabilitiesReady: true,
  setupComplete: true,
  approved: true,
  canBeAvailable: true,
  blockers: [],
);
const _readinessPending = ProviderGarageReadiness(
  businessDetailsComplete: true,
  capabilitiesReady: true,
  setupComplete: true,
  approved: false,
  canBeAvailable: false,
  blockers: ['admin_approval'],
);

ProviderBusiness _business({
  bool approved = false,
  bool available = false,
  ProviderGarageReadiness? readiness,
}) => ProviderBusiness(
  id: 6,
  name: 'Test Garage',
  type: 'garage',
  contactNumber: '0700000000',
  address: 'Test Street',
  area: 'Test Area',
  description: '',
  serviceRadiusKm: 15,
  latitude: 6.853274,
  longitude: 80.032509,
  isAvailable: available,
  isVerified: approved,
  isActive: true,
  readiness: readiness ?? (approved ? _readinessApproved : _readinessPending),
);

class _FakeGarageService implements ProviderWorkflowService {
  ProviderBusiness business = _business();
  List<ProviderCapabilityInfo> saved = [];
  int batchCalls = 0;
  int editCalls = 0;
  int activeCalls = 0;
  int availabilityCalls = 0;
  bool failAvailability = false;

  @override
  Future<ProviderBusiness?> profile() async => business;

  @override
  Future<List<ProviderCapabilityInfo>> listCapabilities() async =>
      List.unmodifiable(saved);

  @override
  Future<List<ProviderOffer>> incomingOffers() async => [];

  @override
  Future<List<ProviderJob>> assignedJobs() async => [];

  @override
  Future<List<ProviderCategory>> listCategories() async => const [
    ProviderCategory(id: 7, name: 'Starting and battery'),
    ProviderCategory(id: 9, name: 'Tyres and wheels'),
  ];

  @override
  Future<ProviderCapabilityOptions> capabilityOptions() async =>
      const ProviderCapabilityOptions(
        vehicleTypes: _types,
        makes: _makes,
        fuelTypes: _fuels,
      );

  @override
  Future<List<ProviderCapabilityInfo>> addCapabilityBatch({
    required List<int> categoryIds,
    required String vehicleType,
    required List<String> supportedMakes,
    required bool supportsAllMakes,
    required List<String> fuelTypes,
    String notes = '',
  }) async {
    batchCalls++;
    for (final category in categoryIds) {
      saved.add(
        ProviderCapabilityInfo(
          id: 10 + category,
          categoryId: category,
          categoryName: category == 7
              ? 'Starting and battery'
              : 'Tyres and wheels',
          vehicleType: vehicleType,
          vehicleTypeLabel: vehicleType == 'car' ? 'Car' : vehicleType,
          fuelTypes: fuelTypes,
          assistanceTypes: const ['assessment'],
          emergency: false,
          isActive: true,
          faultAreaName: null,
          supportedMakes: supportedMakes,
          supportsAllMakes: supportsAllMakes,
          notes: notes,
        ),
      );
    }
    business = _business(readiness: _readinessPending);
    return List.unmodifiable(saved);
  }

  @override
  Future<ProviderCapabilityInfo> editCapability({
    required int id,
    required int categoryId,
    required String vehicleType,
    required List<String> supportedMakes,
    required bool supportsAllMakes,
    required List<String> fuelTypes,
    required String notes,
  }) async {
    editCalls++;
    final before = saved.singleWhere((item) => item.id == id);
    final after = ProviderCapabilityInfo(
      id: id,
      categoryId: categoryId,
      categoryName: before.categoryName,
      vehicleType: vehicleType,
      vehicleTypeLabel: vehicleType == 'car' ? 'Car' : vehicleType,
      fuelTypes: fuelTypes,
      assistanceTypes: before.assistanceTypes,
      emergency: false,
      isActive: before.isActive,
      faultAreaName: before.faultAreaName,
      supportedMakes: supportedMakes,
      supportsAllMakes: supportsAllMakes,
      notes: notes,
    );
    saved[saved.indexOf(before)] = after;
    return after;
  }

  @override
  Future<ProviderCapabilityInfo> setCapabilityActive(
    int id,
    bool active,
  ) async {
    activeCalls++;
    final before = saved.singleWhere((item) => item.id == id);
    final after = ProviderCapabilityInfo(
      id: id,
      categoryId: before.categoryId,
      categoryName: before.categoryName,
      vehicleType: before.vehicleType,
      vehicleTypeLabel: before.vehicleTypeLabel,
      fuelTypes: before.fuelTypes,
      assistanceTypes: before.assistanceTypes,
      emergency: before.emergency,
      isActive: active,
      faultAreaName: before.faultAreaName,
      supportedMakes: before.supportedMakes,
      supportsAllMakes: before.supportsAllMakes,
      notes: before.notes,
    );
    saved[saved.indexOf(before)] = after;
    return after;
  }

  @override
  Future<void> setAvailability(bool enabled) async {
    availabilityCalls++;
    if (failAvailability) {
      throw const ApiException('Network issue', statusCode: 503);
    }
    business = _business(approved: true, available: enabled);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host extends StatefulWidget {
  const _Host({required this.service, required this.initialTab});
  final _FakeGarageService service;
  final int initialTab;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late int _tab;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SingleChildScrollView(
      child: Column(
        children: [
          TextButton(
            key: const Key('test_switch_provider_tab'),
            onPressed: () => setState(() => _tab = _tab == 0 ? 2 : 0),
            child: const Text('Switch test tab'),
          ),
          ProviderHomeScreen(
            username: 'GarageTest',
            service: widget.service,
            selectedTab: _tab,
            onSelectTab: (next) => setState(() => _tab = next),
          ),
        ],
      ),
    ),
  );
}

Future<void> _pumpHost(
  WidgetTester tester,
  _FakeGarageService service, {
  int tab = 2,
}) async {
  tester.view.physicalSize = const Size(1000, 1950);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: _Host(service: service, initialTab: tab),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

ProviderCapabilityInfo _savedCapability() => const ProviderCapabilityInfo(
  id: 17,
  categoryId: 7,
  categoryName: 'Starting and battery',
  vehicleType: 'car',
  vehicleTypeLabel: 'Car',
  fuelTypes: ['petrol'],
  assistanceTypes: ['assessment'],
  emergency: false,
  isActive: true,
  faultAreaName: null,
  supportedMakes: ['toyota'],
);

void main() {
  test(
    'Provider JSON parsing keeps server readiness and explicit make scope',
    () {
      final business = ProviderBusiness.fromJson({
        'id': 6,
        'provider_type': 'garage',
        'business_name': 'Test Garage',
        'contact_number': '0700000000',
        'address': 'Test Street',
        'city_or_area': 'Test Area',
        'description': '',
        'service_radius_km': 15,
        'latitude': '6.853274',
        'longitude': '80.032509',
        'is_available': false,
        'is_verified': false,
        'is_active': true,
        'readiness': {
          'business_details_complete': true,
          'capabilities_ready': true,
          'setup_complete': true,
          'approved': false,
          'can_be_available': false,
          'blockers': ['admin_approval'],
        },
      });
      expect(business.readiness!.setupComplete, true);
      expect(business.readiness!.canBeAvailable, false);
      expect(business.readiness!.blockers, ['admin_approval']);

      final capability = ProviderCapabilityInfo.fromJson({
        'id': 17,
        'issue_category': 7,
        'issue_category_name': 'Starting and battery',
        'vehicle_type': 'car',
        'vehicle_type_display': 'Car',
        'supported_fuel_types': ['petrol'],
        'supported_makes': ['toyota'],
        'supports_all_makes': false,
        'assistance_types': ['assessment'],
        'can_handle_emergency': false,
        'is_active': true,
        'fault_area_name': null,
        'notes': '',
      });
      expect(capability.supportedMakes, ['toyota']);
      expect(capability.supportsAllMakes, false);
    },
  );

  testWidgets('Completed setup displays pending approval, not setup CTA', (
    tester,
  ) async {
    final service = _FakeGarageService()..business = _business();
    await _pumpHost(tester, service, tab: 0);
    expect(
      find.byKey(const Key('provider_admin_approval_status')),
      findsOneWidget,
    );
    expect(find.text('Pending admin approval'), findsOneWidget);
    expect(
      find.byKey(const Key('provider_continue_garage_setup_button')),
      findsNothing,
    );
    final toggle = tester.widget<SwitchListTile>(
      find.byKey(const Key('provider_home_availability_switch')),
    );
    expect(toggle.value, false);
    expect(toggle.onChanged, null);
  });

  testWidgets('Multi-category declaration uses one atomic batch submission', (
    tester,
  ) async {
    final service = _FakeGarageService();
    await _pumpHost(tester, service);
    await _tapVisible(tester, 'provider_add_capability_button');
    expect(
      find.byKey(const Key('provider_capability_editor_dialog')),
      findsOneWidget,
    );
    await _tapVisible(tester, 'provider_capability_category_7');
    await _tapVisible(tester, 'provider_capability_category_9');
    await _tapVisible(tester, 'provider_capability_fuel_petrol');
    await tester.enterText(
      find.byKey(const Key('provider_capability_brand_search')),
      'Toyota',
    );
    await tester.pumpAndSettle();
    await _tapVisible(tester, 'provider_capability_make_toyota');
    await _tapVisible(tester, 'provider_capability_save_button');
    expect(service.batchCalls, 1);
    expect(service.saved.length, 2);
    expect(service.saved.map((c) => c.categoryId).toSet(), {7, 9});
    expect(
      service.saved.every((c) => c.supportedMakes.single == 'toyota'),
      true,
    );
  });

  testWidgets('Edit preserves capability identity and toggle does not create', (
    tester,
  ) async {
    final service = _FakeGarageService()..saved = [_savedCapability()];
    await _pumpHost(tester, service);
    await _tapVisible(tester, 'provider_edit_capability_17');
    expect(find.text('Edit garage capability'), findsOneWidget);
    await _tapVisible(tester, 'provider_capability_fuel_diesel');
    await _tapVisible(tester, 'provider_capability_save_button');
    expect(service.editCalls, 1);
    expect(service.saved.single.id, 17);
    expect(service.saved.single.fuelTypes.toSet(), {'petrol', 'diesel'});
    await _tapVisible(tester, 'provider_capability_active_17');
    expect(find.text('Deactivate this capability?'), findsOneWidget);
    await tester.tap(find.text('Deactivate').last);
    await tester.pumpAndSettle();
    expect(service.activeCalls, 1);
    expect(service.saved.single.isActive, false);
    expect(service.batchCalls, 0);
  });

  testWidgets('Home and Garage toggles use the same persisted availability', (
    tester,
  ) async {
    final service = _FakeGarageService()
      ..business = _business(approved: true)
      ..saved = [_savedCapability()];
    await _pumpHost(tester, service, tab: 0);
    await _tapVisible(tester, 'provider_home_availability_switch');
    expect(find.text('Go available?'), findsOneWidget);
    await tester.tap(find.text('Go available').last);
    await tester.pumpAndSettle();
    expect(service.availabilityCalls, 1);
    expect(service.business.isAvailable, true);
    await _tapVisible(tester, 'test_switch_provider_tab');
    final garage = tester.widget<SwitchListTile>(
      find.byKey(const Key('provider_availability_switch')),
    );
    expect(garage.value, true);
    await _tapVisible(tester, 'provider_availability_switch');
    await tester.tap(find.text('Go unavailable').last);
    await tester.pumpAndSettle();
    await _tapVisible(tester, 'test_switch_provider_tab');
    final home = tester.widget<SwitchListTile>(
      find.byKey(const Key('provider_home_availability_switch')),
    );
    expect(home.value, false);
    expect(service.availabilityCalls, 2);
  });

  for (final destination in <({String key, int subsection, String name})>[
    (key: 'provider_activity_new_offers_tile', subsection: 0, name: 'New'),
    (key: 'provider_activity_active_jobs_tile', subsection: 1, name: 'Active'),
    (key: 'provider_activity_completed_tile', subsection: 2, name: 'Completed'),
  ]) {
    testWidgets('Activity shortcut opens Jobs ${destination.name} subsection', (
      tester,
    ) async {
      final service = _FakeGarageService();
      await _pumpHost(tester, service, tab: 0);
      await _tapVisible(tester, destination.key);
      expect(find.byKey(const Key('provider_jobs_tab_bar')), findsOneWidget);
      final controller = tester.widget<DefaultTabController>(
        find.byType(DefaultTabController),
      );
      expect(controller.initialIndex, destination.subsection);
      expect(find.text('View garage jobs'), findsNothing);
    });
  }

  testWidgets(
    'Capabilities Activity shortcut opens the Garage capability section',
    (tester) async {
      final service = _FakeGarageService()..saved = [_savedCapability()];
      await _pumpHost(tester, service, tab: 0);
      await _tapVisible(tester, 'provider_activity_capabilities_tile');
      expect(
        find.byKey(const Key('provider_edit_capability_17')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('provider_add_capability_button')),
        findsOneWidget,
      );
      expect(find.text('View garage jobs'), findsNothing);
    },
  );

  testWidgets('Failed availability PATCH leaves last confirmed state', (
    tester,
  ) async {
    final service = _FakeGarageService()
      ..business = _business(approved: true)
      ..failAvailability = true;
    await _pumpHost(tester, service, tab: 0);
    await _tapVisible(tester, 'provider_home_availability_switch');
    await tester.tap(find.text('Go available').last);
    await tester.pumpAndSettle();
    expect(service.availabilityCalls, 1);
    expect(service.business.isAvailable, false);
    final home = tester.widget<SwitchListTile>(
      find.byKey(const Key('provider_home_availability_switch')),
    );
    expect(home.value, false);
    expect(
      find.byKey(const Key('provider_action_feedback')),
      findsOneWidget,
    );
    expect(
      find.textContaining('The status will refresh automatically.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Do not repeat the same action without checking.'),
      findsOneWidget,
    );
  });
}
