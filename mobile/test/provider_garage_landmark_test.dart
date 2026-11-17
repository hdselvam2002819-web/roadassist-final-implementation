import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/screens/provider/provider_business_location_picker.dart';

// No real OSM tiles, Photon requests, GPS permissions or Django writes.
Widget _host(void Function(ProviderBusinessPin) onConfirmed) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: ProviderBusinessLocationPicker(
          isSessionCurrent: () => true,
          onConfirmed: onConfirmed,
          initialLatitude: 6.853274,
          initialLongitude: 80.032509,
          initialLocationLabel: 'Original nearby landmark',
          tileLayerOverride: const ColoredBox(color: Colors.white),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Saved landmark pre-fills and a user correction accompanies the pin',
    (tester) async {
      final saved = <ProviderBusinessPin>[];
      await tester.pumpWidget(_host(saved.add));
      final label = find.byKey(const Key('provider_location_label_input'));
      await tester.ensureVisible(label);
      final field = tester.widget<TextField>(label);
      expect(field.controller!.text, 'Original nearby landmark');
      await tester.enterText(label, 'Near Pizza Hut, Malabe');
      await tester.pump();
      final button = find.byKey(const Key('provider_location_confirm_button'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(saved, hasLength(1));
      expect(saved.single.locationLabel, 'Near Pizza Hut, Malabe');
      expect(saved.single.latitude, 6.853274);
      expect(saved.single.longitude, 80.032509);
    },
  );
}
