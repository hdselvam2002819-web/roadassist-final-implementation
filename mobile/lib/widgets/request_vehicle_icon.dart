import 'package:flutter/material.dart';

/// Visual-only icon for the registered vehicle type from the service-request
/// API. Missing or future vehicle types use a neutral vehicle symbol.
IconData requestVehicleIconData(String? vehicleType) => switch (vehicleType) {
  'car' => Icons.directions_car_outlined,
  'motorcycle' => Icons.two_wheeler_outlined,
  'van' => Icons.airport_shuttle_outlined,
  'suv' => Icons.directions_car_filled,
  'truck' => Icons.local_shipping_outlined,
  _ => Icons.commute_outlined,
};

String requestVehicleTypeLabel(String? vehicleType) => switch (vehicleType) {
  'car' => 'Car',
  'motorcycle' => 'Motorcycle',
  'van' => 'Van',
  'suv' => 'SUV',
  'truck' => 'Truck',
  'other' => 'Other vehicle',
  _ => 'Vehicle',
};

/// Reusable top-right icon on Driver requests and Garage offer/job cards.
class RequestVehicleIcon extends StatelessWidget {
  const RequestVehicleIcon({required this.vehicleType, super.key});

  final String? vehicleType;

  @override
  Widget build(BuildContext context) {
    final label = requestVehicleTypeLabel(vehicleType);
    return Tooltip(
      message: label,
      child: Icon(
        requestVehicleIconData(vehicleType),
        size: 30,
        color: Theme.of(context).colorScheme.primary,
        semanticLabel: '$label icon',
      ),
    );
  }
}
