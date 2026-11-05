import 'package:dio/dio.dart';

import '../config/api_config.dart';
import '../models/vehicle_model.dart';
import 'api_client.dart';
import 'api_exception.dart';

class VehicleService {
  VehicleService(this._api);

  final ApiClient _api;

  static const _editableFields = {
    'registration_number',
    'make',
    'model',
    'year',
    'vehicle_type',
    'fuel_type',
  };

  Map<String, Object> _fields(Map<String, Object> fields) {
    if (fields.keys.any((key) => !_editableFields.contains(key))) {
      throw const ApiException('Unexpected vehicle fields.', statusCode: 400);
    }

    return Map<String, Object>.from(fields);
  }

  void _requireStatus(Response<dynamic> response, int expected) {
    if (response.statusCode != expected) {
      throw ApiException(
        'The server did not confirm the vehicle operation.',
        statusCode: response.statusCode,
      );
    }
  }

  VehicleModel _read(
    Response<dynamic> response, {
    required int status,
    int? expectedId,
  }) {
    _requireStatus(response, status);

    try {
      final vehicle = VehicleModel.fromJson(response.data);

      if (expectedId != null && vehicle.id != expectedId) {
        throw const FormatException('Vehicle identity mismatch.');
      }

      return vehicle;
    } on FormatException {
      throw ApiException(
        'The server returned invalid vehicle information. '
        'Refresh vehicles before trying again.',
        statusCode: response.statusCode,
      );
    }
  }

  Future<List<VehicleModel>> listVehicles() async {
    final response = await _api.get(ApiConfig.vehiclesEndpoint);
    _requireStatus(response, 200);

    try {
      final data = response.data;

      if (data is! List) {
        throw const FormatException('Invalid vehicle list.');
      }

      final vehicles = data.map(VehicleModel.fromJson).toList();
      final ids = vehicles.map((vehicle) => vehicle.id).toSet();

      if (ids.length != vehicles.length) {
        throw const FormatException('Duplicate vehicle identities.');
      }

      return List<VehicleModel>.unmodifiable(vehicles);
    } on FormatException {
      throw const ApiException(
        'The vehicle list could not be read safely. Please refresh.',
        statusCode: 200,
      );
    }
  }

  Future<VehicleModel> getVehicle(int id) async {
    final response = await _api.get(ApiConfig.vehicleDetailEndpoint(id));
    return _read(response, status: 200, expectedId: id);
  }

  Future<VehicleModel> createVehicle(Map<String, Object> fields) async {
    final response = await _api.post(
      ApiConfig.vehiclesEndpoint,
      data: _fields(fields),
    );

    return _read(response, status: 201);
  }

  Future<VehicleModel> updateVehicle(int id, Map<String, Object> fields) async {
    final response = await _api.patch(
      ApiConfig.vehicleDetailEndpoint(id),
      data: _fields(fields),
    );

    return _read(response, status: 200, expectedId: id);
  }

  Future<VehicleModel> setActive(int id, bool active) async {
    final response = await _api.patch(
      ApiConfig.vehicleDetailEndpoint(id),
      data: {'is_active': active},
    );

    final vehicle = _read(response, status: 200, expectedId: id);

    if (vehicle.isActive != active) {
      throw const ApiException(
        'The vehicle status change was not confirmed. Refresh vehicles.',
        statusCode: 200,
      );
    }

    return vehicle;
  }
}
