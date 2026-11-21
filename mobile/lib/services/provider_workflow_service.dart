import '../config/api_config.dart';
import 'api_client.dart';
import 'api_exception.dart';

// The Provider API is business-owned: one authenticated operator represents
// a garage. No individual mechanic/staff identity is inferred here.

Map<String, dynamic> _object(Object? value) {
  if (value is Map && value.keys.every((key) => key is String)) {
    return value.cast<String, dynamic>();
  }
  throw const ApiException('The server response could not be verified.');
}

List<dynamic> _rows(Object? value) {
  if (value is List) return value;
  final data = _object(value);
  if (data['results'] is List) return data['results'] as List;
  throw const ApiException('The server list could not be verified.');
}

int _id(Object? value) {
  if (value is int && value > 0) return value;
  throw const ApiException('The server returned an invalid identifier.');
}

String _requiredText(Object? value) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  throw const ApiException('The server returned incomplete information.');
}

String _text(Object? value) => value is String ? value : '';

String? _optionalText(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

bool _flag(Object? value) {
  if (value is bool) return value;
  throw const ApiException(
    'The server returned an invalid availability state.',
  );
}

double? _coordinate(Object? value, double lower, double upper) {
  if (value == null) return null;
  if (value is! String && value is! num) {
    throw const ApiException('The server returned an invalid coordinate.');
  }
  final number = double.tryParse(value.toString());
  if (number == null || !number.isFinite || number < lower || number > upper) {
    throw const ApiException('The server returned an invalid coordinate.');
  }
  return number;
}

String? _amount(Object? value) {
  if (value == null) return null;
  if (value is! String || !RegExp(r'^\d{1,8}\.\d{2}$').hasMatch(value)) {
    throw const ApiException('The server returned an invalid service charge.');
  }
  return value;
}

int _revision(Object? value) {
  if (value is int && value >= 0) return value;
  throw const ApiException('The server returned an invalid charge revision.');
}

String normalizeCharge(String value) {
  final clean = value.trim();
  if (!RegExp(r'^(?:0|[1-9]\d{0,7})(?:\.\d{1,2})?$').hasMatch(clean)) {
    throw const FormatException(
      'Enter an LKR amount from 0.00 to 99999999.99 using at most 2 decimals.',
    );
  }
  final parts = clean.split('.');
  return '${parts.first}.${parts.length == 1 ? '00' : parts.last.padRight(2, '0')}';
}

/// Backend-authoritative garage readiness. Do not infer eligibility in Flutter.
class ProviderGarageReadiness {
  const ProviderGarageReadiness({
    required this.businessDetailsComplete,
    required this.capabilitiesReady,
    required this.setupComplete,
    required this.approved,
    required this.canBeAvailable,
    required this.blockers,
  });

  final bool businessDetailsComplete;
  final bool capabilitiesReady;
  final bool setupComplete;
  final bool approved;
  final bool canBeAvailable;
  final List<String> blockers;

  factory ProviderGarageReadiness.fromJson(Object? value) {
    final data = _object(value);
    final blockers = data['blockers'];
    if (blockers is! List || blockers.any((item) => item is! String)) {
      throw const ApiException(
        'Garage readiness details could not be verified.',
      );
    }
    return ProviderGarageReadiness(
      businessDetailsComplete: _flag(data['business_details_complete']),
      capabilitiesReady: _flag(data['capabilities_ready']),
      setupComplete: _flag(data['setup_complete']),
      approved: _flag(data['approved']),
      canBeAvailable: _flag(data['can_be_available']),
      blockers: List<String>.unmodifiable(blockers.cast<String>()),
    );
  }
}

class ProviderOption {
  const ProviderOption({required this.value, required this.label});
  final String value;
  final String label;

  factory ProviderOption.fromJson(Object? source) {
    final data = _object(source);
    return ProviderOption(
      value: _requiredText(data['value']),
      label: _requiredText(data['label']),
    );
  }
}

class ProviderCapabilityOptions {
  const ProviderCapabilityOptions({
    required this.vehicleTypes,
    required this.makes,
    required this.fuelTypes,
  });
  final List<ProviderOption> vehicleTypes;
  final List<ProviderOption> makes;
  final List<ProviderOption> fuelTypes;

  factory ProviderCapabilityOptions.fromJson(Object? source) {
    final data = _object(source);
    List<ProviderOption> entries(String key) {
      final value = data[key];
      if (value is! List || value.isEmpty) {
        throw const ApiException('Capability choices could not be verified.');
      }
      final parsed = List<ProviderOption>.unmodifiable(
        value.map(ProviderOption.fromJson),
      );
      if (parsed.map((e) => e.value).toSet().length != parsed.length) {
        throw const ApiException('Duplicate capability choices were returned.');
      }
      return parsed;
    }

    return ProviderCapabilityOptions(
      vehicleTypes: entries('vehicle_types'),
      makes: entries('makes'),
      fuelTypes: entries('fuel_types'),
    );
  }
}

class ProviderBusiness {
  const ProviderBusiness({
    required this.id,
    required this.name,
    required this.type,
    required this.contactNumber,
    required this.address,
    required this.area,
    required this.description,
    required this.serviceRadiusKm,
    required this.latitude,
    required this.longitude,
    this.locationLabel = '',
    required this.isAvailable,
    required this.isVerified,
    required this.isActive,
    this.readiness,
  });

  final int id;
  final String name;
  final String type;
  final String contactNumber;
  final String address;
  final String area;
  final String description;
  final int serviceRadiusKm;
  final double? latitude;
  final double? longitude;

  /// Unverified Provider-entered map landmark; distinct from business address.
  final String locationLabel;
  final bool isAvailable;
  final bool isVerified;
  final bool isActive;
  final ProviderGarageReadiness? readiness;

  bool get hasLocation => latitude != null && longitude != null;

  factory ProviderBusiness.fromJson(Object? value) {
    final data = _object(value);
    final radius = data['service_radius_km'];
    if (radius is! int || radius < 1 || radius > 100) {
      throw const ApiException('The service radius could not be verified.');
    }
    final lat = _coordinate(data['latitude'], -90, 90);
    final lon = _coordinate(data['longitude'], -180, 180);
    if ((lat == null) != (lon == null)) {
      throw const ApiException('The business location is incomplete.');
    }
    return ProviderBusiness(
      id: _id(data['id']),
      name: _requiredText(data['business_name']),
      type: _requiredText(data['provider_type']),
      contactNumber: _requiredText(data['contact_number']),
      address: _requiredText(data['address']),
      area: _requiredText(data['city_or_area']),
      description: _text(data['description']),
      serviceRadiusKm: radius,
      latitude: lat,
      longitude: lon,
      locationLabel: _optionalText(data['location_label']) ?? '',
      isAvailable: _flag(data['is_available']),
      isVerified: _flag(data['is_verified']),
      isActive: _flag(data['is_active']),
      readiness: data['readiness'] == null
          ? null
          : ProviderGarageReadiness.fromJson(data['readiness']),
    );
  }
}

class ProviderCategory {
  const ProviderCategory({required this.id, required this.name});
  final int id;
  final String name;

  factory ProviderCategory.fromJson(Object? value) {
    final data = _object(value);
    return ProviderCategory(
      id: _id(data['id']),
      name: _requiredText(data['name']),
    );
  }
}

class ProviderCapabilityInfo {
  const ProviderCapabilityInfo({
    required this.id,
    required this.categoryId,
    required this.categoryName,
    required this.vehicleType,
    required this.vehicleTypeLabel,
    required this.fuelTypes,
    required this.assistanceTypes,
    required this.emergency,
    required this.isActive,
    required this.faultAreaName,
    this.supportedMakes = const [],
    this.supportsAllMakes = false,
    this.notes = '',
  });

  final int id;
  final int categoryId;
  final String categoryName;
  final String vehicleType;
  final String vehicleTypeLabel;
  final List<String> fuelTypes;
  final List<String> assistanceTypes;
  final bool emergency;
  final bool isActive;
  final String? faultAreaName;
  final List<String> supportedMakes;
  final bool supportsAllMakes;
  final String notes;

  factory ProviderCapabilityInfo.fromJson(Object? value) {
    final data = _object(value);
    List<String> choices(String field) {
      final list = data[field];
      if (list is! List || list.any((item) => item is! String)) {
        throw const ApiException(
          'Capability declarations could not be verified.',
        );
      }
      return List<String>.unmodifiable(list.cast<String>());
    }

    return ProviderCapabilityInfo(
      id: _id(data['id']),
      categoryId: _id(data['issue_category']),
      categoryName: _requiredText(data['issue_category_name']),
      vehicleType: _requiredText(data['vehicle_type']),
      vehicleTypeLabel:
          _optionalText(data['vehicle_type_display']) ??
          _requiredText(data['vehicle_type']),
      fuelTypes: choices('supported_fuel_types'),
      assistanceTypes: choices('assistance_types'),
      emergency: _flag(data['can_handle_emergency']),
      isActive: _flag(data['is_active']),
      faultAreaName: _optionalText(data['fault_area_name']),
      supportedMakes: data.containsKey('supported_makes')
          ? choices('supported_makes')
          : const [],
      supportsAllMakes: data.containsKey('supports_all_makes')
          ? _flag(data['supports_all_makes'])
          : false,
      notes: _text(data['notes']),
    );
  }
}

class AssignedMechanicDetails {
  const AssignedMechanicDetails({
    required this.name,
    required this.phone,
    required this.liveLocationUrl,
  });

  final String name;
  final String phone;
  final String? liveLocationUrl;

  factory AssignedMechanicDetails.fromJson(Object? source) {
    final data = _object(source);
    return AssignedMechanicDetails(
      name: _requiredText(data['name']),
      phone: _requiredText(data['phone']),
      liveLocationUrl: _optionalText(data['live_location_url']),
    );
  }
}

class ProviderJob {
  const ProviderJob({
    required this.id,
    required this.status,
    required this.statusLabel,
    required this.vehicle,
    this.vehicleType,
    required this.category,
    required this.issueDescription,
    required this.recommendedAction,
    required this.safetyWarning,
    required this.urgency,
    required this.assistanceType,
    required this.placeLabel,
    required this.breakdownAddress,
    required this.latitude,
    required this.longitude,
    required this.driverNotes,
    required this.driverName,
    required this.driverPhone,
    this.driverProfileImageUrl,
    required this.providerNotes,
    required this.finalCharge,
    required this.chargeRevision,
    required this.workSummary,
    this.paymentStatus = 'unavailable',
    this.assessmentMode = 'unrecorded',
    this.preliminaryAssessment = '',
    this.assignedMechanic,
  });

  final int id;
  final String status;
  final String statusLabel;
  final String vehicle;
  final String? vehicleType;
  final String category;
  final String issueDescription;
  final String recommendedAction;
  final String safetyWarning;
  final String urgency;
  final String? assistanceType;
  final String? placeLabel;
  final String breakdownAddress;
  final double? latitude;
  final double? longitude;
  final String driverNotes;
  final String? driverName;
  final String? driverPhone;
  final String? driverProfileImageUrl;
  final String providerNotes;
  final String? finalCharge;
  final int chargeRevision;
  final String workSummary;
  // Read-only settlement status supplied by the Provider assigned-jobs API.
  // Only the backend can confirm a payment as paid.
  final String paymentStatus;
  final String assessmentMode;
  final String preliminaryAssessment;
  final AssignedMechanicDetails? assignedMechanic;

  // No Driver contact is read from incoming (unaccepted) offers.
  bool get isAssigned => driverName != null;

  String get place {
    if (!isAssigned) {
      return 'Exact location is shared after acceptance.';
    }

    if (placeLabel != null) {
      return placeLabel!;
    }

    final lat = latitude;
    final lon = longitude;

    return lat == null || lon == null
        ? 'Breakdown location unavailable'
        : 'Coordinates: ${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}';
  }

  String? get nextStatus => switch (status) {
    'accepted' => 'on_the_way',
    'on_the_way' => 'arrived',
    'arrived' => 'in_progress',
    'in_progress' => 'awaiting_driver_confirmation',
    _ => null,
  };

  String get nextLabel => switch (nextStatus) {
    'on_the_way' => 'Mark on the way',
    'arrived' => 'Mark arrived',
    'in_progress' => 'Start work',
    'awaiting_driver_confirmation' => 'Mark work finished',
    _ => 'No further progress action',
  };

  factory ProviderJob.fromJson(Object? value, {bool assigned = false}) {
    final data = _object(value);
    final vehicleData = _object(data['vehicle']);
    final report = _object(data['issue_report']);
    final rawMode = report['assessment_mode'];
    final rawAssessment = report['preliminary_assessment'];
    if ((rawMode != null &&
            (rawMode is! String ||
                !{'structured', 'skipped', 'unrecorded'}.contains(rawMode))) ||
        (rawAssessment != null && rawAssessment is! String)) {
      throw const ApiException('The preliminary assessment was invalid.');
    }
    final mode = rawMode == null ? 'unrecorded' : rawMode as String;
    final assessment = mode == 'structured' ? _requiredText(rawAssessment) : '';
    final driver = assigned ? _object(data['driver']) : null;
    if (assigned &&
        driver!['profile_image'] != null &&
        driver['profile_image'] is! String) {
      throw const ApiException('The Driver photo reference was invalid.');
    }
    final lat = assigned
        ? _coordinate(data['breakdown_latitude'], -90, 90)
        : null;

    final lon = assigned
        ? _coordinate(data['breakdown_longitude'], -180, 180)
        : null;

    if (assigned && (lat == null || lon == null)) {
      throw const ApiException('The breakdown location is incomplete.');
    }
    final revision = assigned ? _revision(data['service_charge_revision']) : 0;
    final charge = assigned ? _amount(data['final_service_charge']) : null;
    final rawPaymentStatus = assigned ? data['payment_status'] : null;
    if (rawPaymentStatus != null && rawPaymentStatus is! String) {
      throw const ApiException('The payment status could not be verified.');
    }
    // Backward-compatible for older test fixtures: absent/unknown status
    // never becomes a claim of payment. Only an exact 'paid' is verified.
    final paymentStatus =
        rawPaymentStatus is String &&
            const {
              'paid',
              'pending',
              'no_charge',
              'unavailable',
            }.contains(rawPaymentStatus)
        ? rawPaymentStatus
        : 'unavailable';
    if (assigned && ((charge == null) != (revision == 0))) {
      throw const ApiException('The service charge state is inconsistent.');
    }
    final registration = _optionalText(vehicleData['registration_number']);
    final model = [
      _optionalText(vehicleData['make']),
      _optionalText(vehicleData['model']),
    ].whereType<String>().join(' ');
    return ProviderJob(
      id: _id(data['id']),
      status: _requiredText(data['status']),
      statusLabel:
          _optionalText(data['status_display']) ??
          _requiredText(data['status']).replaceAll('_', ' '),
      vehicle: [model, ?registration].join(' · '),
      vehicleType: _optionalText(vehicleData['vehicle_type']),
      category: _optionalText(data['issue_category_name']) ?? 'Vehicle issue',
      issueDescription: _text(report['description']),
      assessmentMode: mode,
      preliminaryAssessment: assessment,
      recommendedAction: _text(report['recommended_action']),
      safetyWarning: _text(report['safety_warning']),
      urgency:
          _optionalText(data['urgency_level_display']) ??
          _text(data['urgency_level']),
      assistanceType: _optionalText(data['assistance_type']),
      placeLabel: assigned
          ? _optionalText(data['breakdown_place_label'])
          : null,
      breakdownAddress: assigned ? _text(data['breakdown_address']) : '',
      latitude: lat,
      longitude: lon,
      driverNotes: assigned ? _text(data['driver_notes']) : '',
      driverName: assigned
          ? _optionalText(driver!['display_name']) ??
                _requiredText(driver['username'])
          : null,
      driverPhone: assigned ? _optionalText(driver!['phone_number']) : null,
      driverProfileImageUrl: assigned
          ? _optionalText(driver!['profile_image'])
          : null,
      providerNotes: assigned ? _text(data['provider_notes']) : '',
      finalCharge: charge,
      chargeRevision: revision,
      workSummary: assigned ? _text(data['work_summary']) : '',
      paymentStatus: paymentStatus,
      assignedMechanic: assigned && data['assigned_mechanic'] != null
          ? AssignedMechanicDetails.fromJson(data['assigned_mechanic'])
          : null,
    );
  }
}

class ProviderOffer {
  const ProviderOffer({
    required this.matchId,
    required this.job,
    required this.distanceKm,
    required this.matchReason,
  });
  final int matchId;
  final ProviderJob job;
  final String distanceKm;
  final String matchReason;

  factory ProviderOffer.fromJson(Object? value) {
    final data = _object(value);
    if (data['response_status'] != 'pending') {
      throw const ApiException('A non-pending offer was returned.');
    }
    return ProviderOffer(
      matchId: _id(data['id']),
      job: ProviderJob.fromJson(data['service_request']),
      distanceKm: _text(data['distance_km']),
      matchReason: _text(data['match_reason']),
    );
  }
}

class ProviderWorkflowService {
  const ProviderWorkflowService(this._api);
  final ApiClient _api;

  Future<ProviderBusiness?> profile() async {
    try {
      final response = await _api.get(ApiConfig.providerProfileEndpoint);
      if (response.statusCode != 200) {
        throw const ApiException('The garage profile was not confirmed.');
      }
      return ProviderBusiness.fromJson(response.data);
    } on ApiException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<ProviderBusiness> createProfile({
    required String businessName,
    required String contactNumber,
    required String address,
    required String area,
    required int radiusKm,
    required String description,
  }) async {
    final response = await _api.post(
      ApiConfig.providerProfileEndpoint,
      data: <String, Object>{
        'provider_type': 'garage',
        'business_name': businessName.trim(),
        'contact_number': contactNumber.trim(),
        'address': address.trim(),
        'city_or_area': area.trim(),
        'service_radius_km': radiusKm,
        'description': description.trim(),
      },
    );
    if (response.statusCode != 201) {
      throw const ApiException(
        'Garage profile creation could not be confirmed.',
      );
    }
    return ProviderBusiness.fromJson(response.data);
  }

  /// Updates only editable business details; owner and verification stay
  /// server-controlled. A PATCH is never automatically replayed.
  Future<ProviderBusiness> updateProfile({
    required String businessName,
    required String contactNumber,
    required String address,
    required String area,
    required int radiusKm,
    required String description,
  }) async {
    final response = await _api.patch(
      ApiConfig.providerProfileEndpoint,
      data: <String, Object>{
        'business_name': businessName.trim(),
        'contact_number': contactNumber.trim(),
        'address': address.trim(),
        'city_or_area': area.trim(),
        'service_radius_km': radiusKm,
        'description': description.trim(),
      },
    );
    if (response.statusCode != 200) {
      throw const ApiException('Garage details update could not be confirmed.');
    }
    return ProviderBusiness.fromJson(response.data);
  }

  Future<void> setLocation(
    double latitude,
    double longitude, {
    String locationLabel = '',
  }) async {
    final cleanLabel = locationLabel.trim();
    if (cleanLabel.length > 200) {
      throw const FormatException(
        'Location name must be 200 characters or fewer.',
      );
    }
    final response = await _api.patch(
      ApiConfig.providerLocationEndpoint,
      data: <String, Object>{
        'latitude': latitude.toStringAsFixed(6),
        'longitude': longitude.toStringAsFixed(6),
        'location_label': cleanLabel,
      },
    );
    if (response.statusCode != 200) {
      throw const ApiException('Garage location change was not confirmed.');
    }
    final data = _object(response.data);
    if (_coordinate(data['latitude'], -90, 90) == null ||
        _coordinate(data['longitude'], -180, 180) == null ||
        data['location_label'] != cleanLabel) {
      throw const ApiException('Garage location response was invalid.');
    }
  }

  Future<void> setAvailability(bool available) async {
    final response = await _api.patch(
      ApiConfig.providerAvailabilityEndpoint,
      data: <String, Object>{'is_available': available},
    );
    if (response.statusCode != 200 ||
        _object(response.data)['is_available'] != available) {
      throw const ApiException('Garage availability change was not confirmed.');
    }
  }

  Future<List<ProviderCategory>> listCategories() async {
    final response = await _api.get(ApiConfig.providerIssueCategoriesEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Issue categories could not be loaded.');
    }
    return List<ProviderCategory>.unmodifiable(
      _rows(response.data).map(ProviderCategory.fromJson),
    );
  }

  Future<List<ProviderCapabilityInfo>> listCapabilities() async {
    final response = await _api.get(ApiConfig.providerCapabilitiesEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Garage capabilities could not be loaded.');
    }
    return List<ProviderCapabilityInfo>.unmodifiable(
      _rows(response.data).map(ProviderCapabilityInfo.fromJson),
    );
  }

  Future<ProviderCapabilityOptions> capabilityOptions() async {
    final response = await _api.get(
      ApiConfig.providerCapabilityOptionsEndpoint,
    );
    if (response.statusCode != 200) {
      throw const ApiException(
        'Garage capability choices could not be loaded.',
      );
    }
    return ProviderCapabilityOptions.fromJson(response.data);
  }

  /// A multi-category form is one atomic POST, never multiple client POSTs.
  Future<List<ProviderCapabilityInfo>> addCapabilityBatch({
    required List<int> categoryIds,
    required String vehicleType,
    required List<String> supportedMakes,
    required bool supportsAllMakes,
    required List<String> fuelTypes,
    String notes = '',
  }) async {
    final response = await _api.post(
      ApiConfig.providerCapabilityBatchEndpoint,
      data: <String, Object>{
        'issue_category_ids': categoryIds,
        'vehicle_type': vehicleType,
        'supported_makes': supportedMakes,
        'supports_all_makes': supportsAllMakes,
        'supported_fuel_types': fuelTypes,
        'assistance_types': <String>['assessment'],
        'notes': notes.trim(),
      },
    );
    if (response.statusCode != 201) {
      throw const ApiException('Capability creation could not be confirmed.');
    }
    final values = _object(response.data)['capabilities'];
    if (values is! List || values.length != categoryIds.length) {
      throw const ApiException(
        'The saved capability list could not be confirmed.',
      );
    }
    final result = List<ProviderCapabilityInfo>.unmodifiable(
      values.map(ProviderCapabilityInfo.fromJson),
    );
    if (result.map((item) => item.id).toSet().length != result.length ||
        result.map((item) => item.categoryId).toSet().length != result.length ||
        result
            .map((item) => item.categoryId)
            .toSet()
            .difference(categoryIds.toSet())
            .isNotEmpty ||
        categoryIds
            .toSet()
            .difference(result.map((item) => item.categoryId).toSet())
            .isNotEmpty) {
      throw const ApiException(
        'The saved capability response was inconsistent.',
      );
    }
    return result;
  }

  /// PATCH a single existing declaration. Its fault scope and assistance
  /// classification are deliberately preserved by omitting them from the body.
  Future<ProviderCapabilityInfo> editCapability({
    required int id,
    required int categoryId,
    required String vehicleType,
    required List<String> supportedMakes,
    required bool supportsAllMakes,
    required List<String> fuelTypes,
    required String notes,
  }) async {
    final response = await _api.patch(
      ApiConfig.providerCapabilityDetailEndpoint(id),
      data: <String, Object>{
        'issue_category': categoryId,
        'vehicle_type': vehicleType,
        'supported_makes': supportedMakes,
        'supports_all_makes': supportsAllMakes,
        'supported_fuel_types': fuelTypes,
        'notes': notes.trim(),
      },
    );
    if (response.statusCode != 200) {
      throw const ApiException('Capability edit could not be confirmed.');
    }
    final result = ProviderCapabilityInfo.fromJson(response.data);
    if (result.id != id ||
        result.categoryId != categoryId ||
        result.vehicleType != vehicleType ||
        result.supportsAllMakes != supportsAllMakes ||
        result.fuelTypes.toSet().difference(fuelTypes.toSet()).isNotEmpty ||
        fuelTypes.toSet().difference(result.fuelTypes.toSet()).isNotEmpty ||
        result.supportedMakes
            .toSet()
            .difference(supportedMakes.toSet())
            .isNotEmpty ||
        supportedMakes
            .toSet()
            .difference(result.supportedMakes.toSet())
            .isNotEmpty) {
      throw const ApiException('Capability edit response was inconsistent.');
    }
    return result;
  }

  Future<ProviderCapabilityInfo> addCapability({
    required int categoryId,
    required String vehicleType,
    required List<String> fuelTypes,
    required List<String> assistanceTypes,
    bool canHandleEmergency = false,
  }) async {
    final response = await _api.post(
      ApiConfig.providerCapabilitiesEndpoint,
      data: <String, Object?>{
        'issue_category': categoryId,
        'fault_area': null,
        'vehicle_type': vehicleType,
        'supported_fuel_types': fuelTypes,
        'assistance_types': assistanceTypes,
        'can_handle_emergency': canHandleEmergency,
        'is_active': true,
      },
    );
    if (response.statusCode != 201) {
      throw const ApiException('Capability creation could not be confirmed.');
    }
    return ProviderCapabilityInfo.fromJson(response.data);
  }

  Future<ProviderCapabilityInfo> setCapabilityActive(
    int id,
    bool active,
  ) async {
    final response = await _api.patch(
      ApiConfig.providerCapabilityDetailEndpoint(id),
      data: <String, Object>{'is_active': active},
    );
    if (response.statusCode != 200) {
      throw const ApiException('Capability change could not be confirmed.');
    }
    final item = ProviderCapabilityInfo.fromJson(response.data);
    if (item.id != id || item.isActive != active) {
      throw const ApiException('Capability change response was inconsistent.');
    }
    return item;
  }

  Future<List<ProviderOffer>> incomingOffers() async {
    final response = await _api.get(ApiConfig.providerIncomingEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Incoming offers could not be loaded.');
    }
    return List<ProviderOffer>.unmodifiable(
      _rows(response.data).map(ProviderOffer.fromJson),
    );
  }

  Future<List<ProviderJob>> assignedJobs() async {
    final response = await _api.get(ApiConfig.providerAssignedEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Assigned jobs could not be loaded.');
    }
    return List<ProviderJob>.unmodifiable(
      _rows(response.data)
          .map((row) => ProviderJob.fromJson(row, assigned: true)),
    );
  }

  Future<ProviderJob> jobDetail(int id) async {
    final response = await _api.get(
      ApiConfig.providerAssignedDetailEndpoint(id),
    );
    if (response.statusCode != 200) {
      throw const ApiException('Assigned job details could not be loaded.');
    }
    final job = ProviderJob.fromJson(response.data, assigned: true);
    if (job.id != id) {
      throw const ApiException('Assigned job response did not match.');
    }
    return job;
  }

  Future<ProviderJob> acceptOffer(int matchId) async {
    final response = await _api.post(
      ApiConfig.providerMatchAcceptEndpoint(matchId),
    );
    final data = _object(response.data);
    if (response.statusCode != 200 ||
        data['response_status'] != 'accepted' ||
        data['match_id'] != matchId) {
      throw const ApiException('Offer acceptance could not be confirmed.');
    }
    final job = ProviderJob.fromJson(data['service_request'], assigned: true);
    if (job.status != 'accepted') {
      throw const ApiException('Offer acceptance status was inconsistent.');
    }
    return job;
  }

  Future<void> rejectOffer(int matchId) async {
    final response = await _api.post(
      ApiConfig.providerMatchRejectEndpoint(matchId),
    );
    final data = _object(response.data);
    if (response.statusCode != 200 ||
        data['match_id'] != matchId ||
        data['response_status'] != 'rejected') {
      throw const ApiException('Offer rejection could not be confirmed.');
    }
  }

  /// Assign or update the mechanic for exactly one accepted garage job.
  /// The backend validates required fields, consent and ownership.
  Future<ProviderJob> saveAssignedMechanic(
    int jobId, {
    required String name,
    required String phone,
    required String liveLocationUrl,
  }) async {
    final response = await _api.patch(
      '${ApiConfig.providerAssignedDetailEndpoint(jobId)}mechanic/',
      data: <String, Object>{
        'name': name.trim(),
        'phone': phone.trim(),
        'live_location_url': liveLocationUrl.trim(),
        'consent_confirmed': true,
      },
    );
    final root = _object(response.data);
    if (response.statusCode != 200 || root['service_request'] == null) {
      throw const ApiException('Mechanic details could not be confirmed.');
    }
    final job = ProviderJob.fromJson(root['service_request'], assigned: true);
    final mechanic = job.assignedMechanic;
    if (job.id != jobId || mechanic == null ||
        mechanic.name != name.trim() ||
        mechanic.phone != phone.trim() ||
        mechanic.liveLocationUrl != liveLocationUrl.trim()) {
      throw const ApiException('The saved mechanic details could not be verified.');
    }
    return job;
  }

  Future<ProviderJob> advanceJob(
    int jobId, {
    required String newStatus,
    String? providerNotes,
    String? charge,
    String? workSummary,
  }) async {
    final payload = <String, Object>{'status': newStatus};
    if (providerNotes != null && providerNotes.trim().isNotEmpty) {
      payload['provider_notes'] = providerNotes.trim();
    }
    if (newStatus == 'awaiting_driver_confirmation') {
      if (charge == null || workSummary == null || workSummary.trim().isEmpty) {
        throw const FormatException('Enter the final charge and work summary.');
      }
      payload['final_service_charge'] = normalizeCharge(charge);
      payload['work_summary'] = workSummary.trim();
    }
    final response = await _api.patch(
      ApiConfig.providerAssignedStatusEndpoint(jobId),
      data: payload,
    );
    final root = _object(response.data);
    if (response.statusCode != 200 || root['service_request'] == null) {
      throw const ApiException('Job status change could not be confirmed.');
    }
    final job = ProviderJob.fromJson(root['service_request'], assigned: true);
    if (job.id != jobId || job.status != newStatus) {
      throw const ApiException('The updated job status could not be verified.');
    }
    return job;
  }

  Future<ProviderJob> correctCharge(
    int jobId, {
    required int expectedRevision,
    required String charge,
    required String reason,
  }) async {
    if (expectedRevision < 1 ||
        reason.trim().isEmpty ||
        reason.trim().length > 500) {
      throw const FormatException(
        'Enter a correction reason of 1–500 characters.',
      );
    }
    final response = await _api.patch(
      ApiConfig.providerAssignedChargeEndpoint(jobId),
      data: <String, Object>{
        'expected_charge_revision': expectedRevision,
        'final_service_charge': normalizeCharge(charge),
        'reason': reason.trim(),
      },
    );
    final root = _object(response.data);
    if (response.statusCode != 200 || root['service_request'] == null) {
      throw const ApiException('Charge correction could not be confirmed.');
    }
    final job = ProviderJob.fromJson(root['service_request'], assigned: true);
    if (job.id != jobId ||
        job.status != 'awaiting_driver_confirmation' ||
        job.chargeRevision != expectedRevision + 1) {
      throw const ApiException(
        'Charge correction response could not be verified.',
      );
    }
    return job;
  }
}
