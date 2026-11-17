import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:roadassist_mobile/screens/provider/provider_home_screen.dart';
import 'package:roadassist_mobile/services/api_exception.dart';
import 'package:roadassist_mobile/services/provider_workflow_service.dart';

// Controlled service fake. The existing ApiClient tests cover real JWT renewal.
class _FakeProviderService implements ProviderWorkflowService {
  ProviderBusiness? business;
  int profileReads = 0;
  int creationPosts = 0;
  Future<ProviderBusiness?> Function(int call)? profileReply;
  Future<ProviderBusiness> Function(int call)? createReply;

  @override
  Future<ProviderBusiness?> profile() async {
    profileReads++;
    if (profileReply != null) return profileReply!(profileReads);
    return business;
  }

  @override
  Future<ProviderBusiness> createProfile({
    required String businessName,
    required String contactNumber,
    required String address,
    required String area,
    required int radiusKm,
    required String description,
  }) async {
    creationPosts++;
    if (createReply != null) return createReply!(creationPosts);
    business = _business;
    return _business;
  }

  @override
  Future<List<ProviderCategory>> listCategories() async => [];

  @override
  Future<List<ProviderCapabilityInfo>> listCapabilities() async => [];

  @override
  Future<List<ProviderOffer>> incomingOffers() async => [];

  @override
  Future<List<ProviderJob>> assignedJobs() async => [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _business = ProviderBusiness(
  id: 6,
  name: 'RoadAssist Demo Garage',
  type: 'garage',
  contactNumber: '0700000000',
  address: 'Test Street (fictional), Malabe',
  area: 'Malabe',
  description: 'Fictional testing garage',
  serviceRadiusKm: 15,
  latitude: null,
  longitude: null,
  isAvailable: false,
  isVerified: false,
  isActive: true,
);

Future<void> _form(WidgetTester tester, _FakeProviderService fake) async {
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
            service: fake,
            selectedTab: 2,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final fields = find.byType(TextFormField);
  expect(fields, findsNWidgets(6));
  await tester.enterText(fields.at(0), 'RoadAssist Demo Garage');
  await tester.enterText(fields.at(1), '0700000000');
  await tester.enterText(fields.at(2), 'Test Street (fictional), Malabe');
  await tester.enterText(fields.at(3), 'Malabe');
  await tester.enterText(fields.at(5), 'Fictional testing garage');
  await tester.pump();
}

Future<void> _submit(WidgetTester tester) async {
  final button = find.byKey(const Key('provider_create_business_button'));
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'expired preflight prevents registration POST and retains draft',
    (tester) async {
      final fake = _FakeProviderService()
        ..profileReply = (call) async {
          if (call == 2) {
            throw const ApiException('Session expired', statusCode: 401);
          }
          return null;
        };
      await _form(tester, fake);
      await _submit(tester);
      expect(fake.creationPosts, 0);
      expect(
        find.textContaining('No registration was submitted'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('provider_create_business_button')),
        findsOneWidget,
      );
    },
  );

  testWidgets('preflight detects existing profile and never sends POST', (
    tester,
  ) async {
    final fake = _FakeProviderService()
      ..profileReply = (call) async => call == 1 ? null : _business;
    await _form(tester, fake);
    await _submit(tester);
    expect(fake.creationPosts, 0);
    expect(find.textContaining('already exists'), findsOneWidget);
  });

  testWidgets('successful registration sends one POST', (tester) async {
    final fake = _FakeProviderService();
    await _form(tester, fake);
    await _submit(tester);
    expect(fake.creationPosts, 1);
    expect(fake.business?.id, 6);
    expect(find.text('Garage profile'), findsOneWidget);
  });

  testWidgets('uncertain POST saved on server: GET reconciles without replay', (
    tester,
  ) async {
    final fake = _FakeProviderService();
    fake.profileReply = (call) async => call < 3 ? null : _business;
    fake.createReply = (_) async =>
        throw const ApiException('Unable to connect. Please try again.');
    await _form(tester, fake);
    await _submit(tester);
    expect(fake.creationPosts, 1);
    expect(find.textContaining('exists on the server'), findsOneWidget);
  });

  testWidgets('uncertain POST with no record locks out another POST', (
    tester,
  ) async {
    final fake = _FakeProviderService()
      ..createReply = (_) async =>
          throw const ApiException('Unable to connect. Please try again.');
    await _form(tester, fake);
    await _submit(tester);
    expect(fake.creationPosts, 1);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('provider_create_business_button')),
    );
    expect(button.onPressed, isNull);
    expect(find.textContaining('result remains uncertain'), findsOneWidget);
  });

  testWidgets('explicit POST 401 and verified absence permits a new user tap', (
    tester,
  ) async {
    final fake = _FakeProviderService();
    fake.profileReply = (call) async => call >= 5 ? _business : null;
    fake.createReply = (call) async {
      if (call == 1) {
        throw const ApiException('Expired credentials', statusCode: 401);
      }
      return _business;
    };
    await _form(tester, fake);
    await _submit(tester);
    expect(fake.creationPosts, 1);
    expect(
      find.textContaining('earlier registration was not authorized'),
      findsOneWidget,
    );
    await _submit(tester);
    expect(fake.creationPosts, 2);
  });
}
