import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/widgets/request_vehicle_icon.dart';

void main() {
  final iconCases = <String?, IconData>{
    'car': Icons.directions_car_outlined,
    'motorcycle': Icons.two_wheeler_outlined,
    'van': Icons.airport_shuttle_outlined,
    'suv': Icons.directions_car_filled,
    'truck': Icons.local_shipping_outlined,
    'other': Icons.commute_outlined,
    null: Icons.commute_outlined,
  };

  for (final entry in iconCases.entries) {
    testWidgets('Request vehicle icon maps ${entry.key ?? 'unknown'} safely',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RequestVehicleIcon(vehicleType: entry.key),
        ),
      ));
      expect(find.byIcon(entry.value), findsOneWidget);
    });
  }
}
