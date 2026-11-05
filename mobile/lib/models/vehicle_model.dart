class VehicleModel {
  const VehicleModel({
    required this.id,
    required this.registrationNumber,
    required this.make,
    required this.model,
    required this.year,
    required this.vehicleType,
    required this.fuelType,
    required this.isActive,
    required this.createdAt,
    required this.updatedAt,
  });

  static const vehicleTypes = <String, String>{
    'car': 'Car',
    'motorcycle': 'Motorcycle',
    'van': 'Van',
    'suv': 'SUV',
    'truck': 'Truck',
    'other': 'Other',
  };

  static const fuelTypes = <String, String>{
    'petrol': 'Petrol',
    'diesel': 'Diesel',
    'hybrid': 'Hybrid',
    'electric': 'Electric',
    'other': 'Other',
  };

  final int id;
  final String registrationNumber;
  final String make;
  final String model;
  final int year;
  final String vehicleType;
  final String fuelType;
  final bool isActive;
  final DateTime createdAt;
  final DateTime updatedAt;

  String get vehicleTypeLabel => vehicleTypes[vehicleType] ?? 'Unknown';
  String get fuelTypeLabel => fuelTypes[fuelType] ?? 'Unknown';

  factory VehicleModel.fromJson(Object? data) {
    if (data is! Map || data.keys.any((key) => key is! String)) {
      throw const FormatException('Invalid vehicle response.');
    }

    final id = data['id'];
    final registration = data['registration_number'];
    final make = data['make'];
    final model = data['model'];
    final year = data['year'];
    final type = data['vehicle_type'];
    final fuel = data['fuel_type'];
    final active = data['is_active'];
    final created = data['created_at'];
    final updated = data['updated_at'];

    if (id is! int ||
        id <= 0 ||
        registration is! String ||
        registration.trim().isEmpty ||
        registration.length > 20 ||
        make is! String ||
        make.trim().isEmpty ||
        make.length > 50 ||
        model is! String ||
        model.trim().isEmpty ||
        model.length > 50 ||
        year is! int ||
        year < 1900 ||
        year > 2100 ||
        type is! String ||
        !vehicleTypes.containsKey(type) ||
        fuel is! String ||
        !fuelTypes.containsKey(fuel) ||
        active is! bool ||
        created is! String ||
        updated is! String) {
      throw const FormatException('Invalid vehicle response.');
    }

    final createdAt = DateTime.tryParse(created);
    final updatedAt = DateTime.tryParse(updated);

    if (createdAt == null || updatedAt == null) {
      throw const FormatException('Invalid vehicle timestamps.');
    }

    return VehicleModel(
      id: id,
      registrationNumber: registration,
      make: make,
      model: model,
      year: year,
      vehicleType: type,
      fuelType: fuel,
      isActive: active,
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }
}
