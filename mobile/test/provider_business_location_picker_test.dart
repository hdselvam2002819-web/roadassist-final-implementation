import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/provider/provider_business_location_picker.dart';

// A deliberately inert map layer: widget tests must never require OSM/Photon.
const _tiles = ColoredBox(color: Colors.white);

Widget _host({
  required void Function(ProviderBusinessPin) onConfirmed,
  bool Function()? isSessionCurrent,
  double? initialLatitude,
  double? initialLongitude,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: ProviderBusinessLocationPicker(
          isSessionCurrent: isSessionCurrent ?? () => true,
          onConfirmed: onConfirmed,
          initialLatitude: initialLatitude,
          initialLongitude: initialLongitude,
          tileLayerOverride: _tiles,
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('New garage needs a confirmed pin, not just map browsing', (
    tester,
  ) async {
    await tester.pumpWidget(_host(onConfirmed: (_) {}));
    expect(find.byKey(const Key('provider_location_map')), findsOneWidget);
    expect(find.byKey(const Key('provider_map_surface')), findsOneWidget);
    expect(
      find.byKey(const Key('provider_location_unselected')),
      findsOneWidget,
    );
    final save = tester.widget<FilledButton>(
      find.byKey(const Key('provider_location_confirm_button')),
    );
    expect(save.onPressed, isNull);
    expect(find.text('Search places'), findsNothing);
  });

  testWidgets(
    'Search uses Driver-style suggestions rather than a search button',
    (tester) async {
      await tester.pumpWidget(_host(onConfirmed: (_) {}));
      final toggle = find.byKey(const Key('provider_location_toggle_search'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pump();
      final field = find.byKey(const Key('provider_location_search_input'));
      expect(field, findsOneWidget);
      expect(find.text('Search places'), findsNothing);
      // Fewer than three characters never starts a Photon request or timer.
      await tester.enterText(field, 'Ma');
      await tester.pump();
      expect(
        find.byKey(const Key('provider_location_search_loading')),
        findsNothing,
      );
      await tester.tap(toggle);
      await tester.pump();
      expect(field, findsNothing);
    },
  );

  testWidgets(
    'Existing garage pin stays intact and saves exactly once on tap',
    (tester) async {
      final saved = <ProviderBusinessPin>[];
      await tester.pumpWidget(
        _host(
          onConfirmed: saved.add,
          initialLatitude: 6.9147,
          initialLongitude: 79.9712,
        ),
      );
      expect(find.byKey(const Key('provider_location_pin')), findsOneWidget);
      expect(find.textContaining('6.914700'), findsOneWidget);
      final button = find.byKey(const Key('provider_location_confirm_button'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(saved, hasLength(1));
      expect(saved.single.latitude, 6.9147);
      expect(saved.single.longitude, 79.9712);
    },
  );

  testWidgets('Map State persists when search UI is opened or closed', (
    tester,
  ) async {
    await tester.pumpWidget(_host(onConfirmed: (_) {}));
    final map = find.byType(FlutterMap);
    final originalState = tester.state(map);
    final toggle = find.byKey(const Key('provider_location_toggle_search'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    expect(tester.state(map), same(originalState));
    await tester.tap(toggle);
    await tester.pump();
    expect(tester.state(map), same(originalState));
  });

  testWidgets('Expired account scope does not render another Provider picker', (
    tester,
  ) async {
    bool active = false;
    await tester.pumpWidget(
      _host(onConfirmed: (_) {}, isSessionCurrent: () => active),
    );
    expect(
      find.byKey(const Key('provider_business_location_picker')),
      findsNothing,
    );
  });
}
