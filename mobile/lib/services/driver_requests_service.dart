import '../config/api_config.dart';
import 'api_client.dart';
import 'api_exception.dart';

/// Presentation-only grouping. The authoritative Django status is unchanged.
int driverRequestTabForStatus(String status) => switch (status) {
  'requested' || 'matched' => 0,
  'completed' || 'cancelled' => 2,
  // Includes accepted, on_the_way, arrived, in_progress, and
  // awaiting_driver_confirmation. Unknown future statuses remain visible.
  _ => 1,
};

/// Select the tab containing the authenticated Driver's blocking request.
/// Eligibility alone reports only active_request, without its status.
int? blockingRequestTabFromStatuses(Iterable<String> statuses) {
  final outstanding = statuses.where(
    (status) => status != 'completed' && status != 'cancelled',
  );
  if (outstanding.any((status) => driverRequestTabForStatus(status) == 1)) {
    return 1;
  }
  if (outstanding.any((status) => driverRequestTabForStatus(status) == 0)) {
    return 0;
  }
  return null;
}

String driverRequestFriendlyStatus(String status, String serverLabel) =>
    switch (status) {
      'matched' => 'Pending response',
      'awaiting_driver_confirmation' => 'Confirm completed work',
      'on_the_way' => 'Mechanic on the way',
      'arrived' => 'Mechanic arrived',
      'in_progress' => 'Work in progress',
      _ => serverLabel,
    };

String driverRequestHistoryLabel(String status, String serverLabel) =>
    status == 'matched'
    ? 'Offers created'
    : driverRequestFriendlyStatus(status, serverLabel);

String driverRequestHistoryNote(String status, String note) {
  final trimmed = note.trim();
  if (status == 'matched' &&
      trimmed == 'Suitable Provider matches were generated.') {
    return 'Suitable garages can now review your request.';
  }
  if (status == 'requested' &&
      RegExp(r'^Provider search round \d+ started\.').hasMatch(trimmed)) {
    return 'You asked RoadAssist to find an available provider again.';
  }
  return note;
}

/// A provider is visible to a driver only after Django has accepted one.
class DriverRequestProvider {
  const DriverRequestProvider({
    required this.name,
    required this.phone,
    required this.area,
    required this.type,
    this.address = '',
    this.latitude,
    this.longitude,
    this.profileImageUrl,
  });

  final String name;
  final String phone;
  final String area;
  final String type;
  final String address;
  final double? latitude;
  final double? longitude;
  final String? profileImageUrl;
}

class DriverRequestEvent {
  const DriverRequestEvent({
    required this.status,
    required this.label,
    required this.note,
    required this.timestamp,
  });

  final String status;
  final String label;
  final String note;
  final DateTime? timestamp;
}

class DriverMatchingInfo {
  const DriverMatchingInfo({
    required this.state,
    required this.pendingCount,
    required this.canRetry,
    required this.revision,
    required this.retryAfterSeconds,
    required this.reason,
  });

  final String state;
  final int pendingCount;
  final bool canRetry;
  final int revision;
  final int retryAfterSeconds;
  final String reason;

  factory DriverMatchingInfo.fromJson(Object? value) {
    if (value is! Map) {
      throw const ApiException('Provider-search status could not be verified.');
    }

    final state = value['state'];
    final pending = value['pending_count'];
    final retry = value['can_retry'];
    final revision = value['revision'];
    final wait = value['retry_after_seconds'];
    final reason = value['reason'];

    if (state is! String ||
        !{
          'closed',
          'waiting',
          'no_match',
          'declined',
          'expired',
          'unavailable',
        }.contains(state) ||
        pending is! int ||
        pending < 0 ||
        retry is! bool ||
        revision is! int ||
        revision < 1 ||
        wait is! int ||
        wait < 0 ||
        reason is! String ||
        (state == 'waiting' && pending == 0) ||
        (retry &&
            (pending != 0 ||
                wait != 0 ||
                state == 'closed' ||
                state == 'waiting' ||
                reason != 'ready'))) {
      throw const ApiException('Provider-search status could not be verified.');
    }

    return DriverMatchingInfo(
      state: state,
      pendingCount: pending,
      canRetry: retry,
      revision: revision,
      retryAfterSeconds: wait,
      reason: reason,
    );
  }

  String get heading {
    if (reason == 'offer_limit') {
      return 'No suitable providers available right now';
    }

    return switch (state) {
      'waiting' => 'Waiting for a provider',
      'declined' => 'No provider accepted your request',
      'expired' => 'No provider responded in time',
      'no_match' => 'No suitable providers available',
      _ => 'Previous offers are no longer available',
    };
  }

  String get message {
    if (reason == 'offer_limit') {
      return 'No suitable providers are available for this request right now. '
          'Requests refresh automatically to check availability. '
          'You can still cancel this request.';
    }

    if (reason == 'emergency') {
      return 'Ordinary garage emergency dispatch is unavailable. Follow '
          'your saved safety guidance and contact emergency services '
          'if there is immediate danger.';
    }

    if ({'context', 'another_request', 'legacy'}.contains(reason)) {
      return 'Another search is not available for this request. Review its '
          'details and safety guidance. An unaccepted request can still '
          'be cancelled.';
    }

    final text = switch (state) {
      'waiting' =>
        "Your request has been sent to suitable providers. "
            "We're waiting for a response.",
      'declined' =>
        'All current offers were declined. You can try '
            'finding an available provider again.',
      'expired' =>
        'The response windows ended without an acceptance. '
            'You can try finding an available provider again.',
      'no_match' =>
        'No suitable providers are available right now. '
            'You can try again or cancel your request.',
      _ =>
        'The previous offers no longer qualify. You can try '
            'finding an available provider again.',
    };

    return retryAfterSeconds == 0
        ? text
        : '$text Please wait about $retryAfterSeconds seconds before '
              'another search.';
  }
}

/// Validated, driver-owned data received from the authenticated Django API.
/// The UI never guesses that a payment was made or a provider accepted.
class DriverAssignedMechanic {
  const DriverAssignedMechanic({
    required this.name,
    required this.phone,
    this.liveLocationUrl,
  });

  final String name;
  final String phone;
  final String? liveLocationUrl;

  factory DriverAssignedMechanic.fromJson(Object? source) {
    if (source is! Map || source['name'] is! String ||
        source['phone'] is! String ||
        (source['live_location_url'] != null &&
            source['live_location_url'] is! String)) {
      throw const ApiException('The assigned mechanic details were invalid.');
    }
    final name = (source['name'] as String).trim();
    final phone = (source['phone'] as String).trim();
    if (name.isEmpty || phone.isEmpty) {
      throw const ApiException('The assigned mechanic details were incomplete.');
    }
    return DriverAssignedMechanic(
      name: name,
      phone: phone,
      liveLocationUrl: source['live_location_url'] as String?,
    );
  }
}

class DriverRequestInfo {
  const DriverRequestInfo({
    required this.id,
    required this.vehicleId,
    required this.reportId,
    required this.vehicleLabel,
    this.vehicleType,
    required this.categoryName,
    required this.issueDescription,
    required this.status,
    required this.statusLabel,
    required this.assistanceType,
    required this.urgency,
    required this.address,
    required this.latitude,
    required this.longitude,
    required this.driverNotes,
    required this.requestedAt,
    required this.provider,
    required this.paymentEligible,
    required this.history,
    this.paymentStatus,
    this.breakdownPlaceLabel,
    this.finalServiceCharge,
    this.serviceChargeCurrency,
    this.serviceChargeRevision = 0,
    this.workSummary = '',
    this.matching,
    this.assignedMechanic,
  });

  final int id;
  final int vehicleId;
  final int reportId;
  final String vehicleLabel;
  final String? vehicleType;
  final String categoryName;
  final String issueDescription;
  final String status;
  final String statusLabel;
  final String? assistanceType; // May be null on permitted legacy records.
  final String urgency;
  final String address;
  final String? breakdownPlaceLabel;
  final double latitude;
  final double longitude;
  final String driverNotes;
  final DateTime? requestedAt;
  final DriverRequestProvider? provider;
  final bool paymentEligible;
  /// From the authenticated backend; optional for old test fixtures.
  final String? paymentStatus;
  final List<DriverRequestEvent> history;

  /// Server-recorded decimal string; never calculate the payable amount
  /// using a floating-point value in the mobile app.
  final String? finalServiceCharge;
  final String? serviceChargeCurrency;
  final int serviceChargeRevision;
  final String workSummary;
  final DriverMatchingInfo? matching;
  final DriverAssignedMechanic? assignedMechanic;

  bool get hasRecordedCharge => finalServiceCharge != null;

  String get formattedServiceCharge => finalServiceCharge == null
      ? 'Not recorded'
      : '${serviceChargeCurrency ?? 'LKR'} $finalServiceCharge';

  String get breakdownLocationLabel {
    final label = breakdownPlaceLabel?.trim();
    return label == null || label.isEmpty
        ? 'Coordinates: ${latitude.toStringAsFixed(6)}, '
              '${longitude.toStringAsFixed(6)}'
        : label;
  }

  bool get canCancel =>
      provider == null && (status == 'requested' || status == 'matched');

  bool get canConfirmCompletion =>
      status == 'awaiting_driver_confirmation' && provider != null;

  bool get isCompletedAwaitingPayment =>
      status == 'completed' && paymentEligible &&
      paymentStatus != 'paid' && paymentStatus != 'no_charge';

  bool get isPaid => status == 'completed' && paymentStatus == 'paid';

  bool get isNoCharge =>
      status == 'completed' && paymentStatus == 'no_charge';

  bool get canStartCheckout =>
      isCompletedAwaitingPayment && hasRecordedCharge &&
      finalServiceCharge != '0.00';

  String get assistanceLabel => switch (assistanceType) {
    'assessment' => 'Roadside assistance',
    'recovery' => 'Recovery / towing',
    _ => 'Not recorded (legacy request)',
  };
}

/// Server-authoritative request history and permitted driver actions.
/// POST actions are never retried here, even if a response is ambiguous.
class DriverRequestsService {
  DriverRequestsService(this._api);

  final ApiClient _api;

  Future<List<DriverRequestInfo>> listRequests() async {
    final response = await _api.get(ApiConfig.serviceRequestsEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Could not load your assistance requests.');
    }
    final root = _map(response.data);
    final rows = response.data is List ? response.data : root?['results'];
    if (rows is! List) {
      throw const ApiException('The request list could not be verified.');
    }
    final requests = <DriverRequestInfo>[];
    for (final row in rows) {
      requests.add(_parseRequest(row));
    }
    requests.sort((a, b) {
      final at = a.requestedAt;
      final bt = b.requestedAt;
      if (at != null && bt != null) {
        final byDate = bt.compareTo(at);
        if (byDate != 0) {
          return byDate;
        }
      }
      return b.id.compareTo(a.id);
    });
    return List<DriverRequestInfo>.unmodifiable(requests);
  }

  /// Creates/reuses a server-priced Stripe TEST Checkout session.
  /// The app never sends an amount, and never treats a browser return as paid.
  Future<Uri> createCheckout(int requestId) async {
    if (requestId <= 0) {
      throw const ApiException('Invalid service request.');
    }
    final response = await _api.post(ApiConfig.paymentCheckoutEndpoint(requestId));
    final root = _map(response.data);
    final url = root?['checkout_url'];
    if (response.statusCode != 200 || url is! String) {
      throw const ApiException('Checkout was not confirmed by the server.');
    }
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' ||
        uri.host != 'checkout.stripe.com' ||
        root?['payment_status'] != 'pending') {
      throw const ApiException('The payment checkout link was invalid.');
    }
    return uri;
  }

  Future<DriverRequestInfo> requestDetail(int id) async {
    final response = await _api.get(ApiConfig.serviceRequestDetailEndpoint(id));
    if (response.statusCode != 200) {
      throw const ApiException('Could not load request details.');
    }
    final request = _parseRequest(response.data);
    if (request.id != id) {
      throw const ApiException('The request details could not be verified.');
    }
    return request;
  }

  Future<DriverRequestInfo> retryMatching(
    int id, {
    required int expectedRevision,
  }) async {
    if (id <= 0 || expectedRevision < 1) {
      throw const ApiException('The provider-search reference is invalid.');
    }

    final response = await _api.post(
      '${ApiConfig.serviceRequestDetailEndpoint(id)}retry-matching/',
      data: {'expected_revision': expectedRevision},
    );

    final root = _map(response.data);

    if (response.statusCode != 200 || root == null) {
      throw const ApiException('The provider search was not confirmed.');
    }

    final updated = _parseRequest(root['service_request']);

    if (updated.id != id ||
        updated.matching == null ||
        updated.matching!.revision <= expectedRevision) {
      throw const ApiException('The provider search was not confirmed.');
    }

    return updated;
  }

  Future<DriverRequestInfo> cancel(int id) async {
    final response = await _api.post(
      ApiConfig.serviceRequestCancelEndpoint(id),
    );
    return _confirmedAction(
      response.statusCode,
      response.data,
      id,
      'cancelled',
    );
  }

  /// Confirms ONLY the exact charge and revision visible to the Driver.
  /// For historical requests without a recorded charge, omit both fields.
  /// This POST is never automatically retried.
  Future<DriverRequestInfo> confirmCompletion(
    int id, {
    String? reviewedServiceCharge,
    int? reviewedServiceChargeRevision,
  }) async {
    if ((reviewedServiceCharge == null) !=
        (reviewedServiceChargeRevision == null)) {
      throw const ApiException('Review the latest service charge first.');
    }
    final payload = <String, dynamic>{};
    if (reviewedServiceCharge != null) {
      if (!_validCharge(reviewedServiceCharge) ||
          reviewedServiceChargeRevision == null ||
          reviewedServiceChargeRevision < 1) {
        throw const ApiException('The reviewed charge is invalid. Refresh.');
      }
      payload['reviewed_service_charge'] = reviewedServiceCharge;
      payload['reviewed_service_charge_revision'] =
          reviewedServiceChargeRevision;
    }
    final response = await _api.post(
      ApiConfig.serviceRequestConfirmCompletionEndpoint(id),
      data: payload.isEmpty ? null : payload,
    );
    return _confirmedAction(
      response.statusCode,
      response.data,
      id,
      'completed',
    );
  }

  DriverRequestInfo _confirmedAction(
    int? statusCode,
    Object? responseData,
    int expectedId,
    String expectedStatus,
  ) {
    final root = _map(responseData);
    if (statusCode != 200 || root?['service_request'] == null) {
      throw const ApiException(
        'The server did not confirm the action. Check the latest request status.',
      );
    }
    final updated = _parseRequest(root!['service_request']);
    if (updated.id != expectedId || updated.status != expectedStatus) {
      throw const ApiException(
        'The server did not confirm the action. Check the latest request status.',
      );
    }
    return updated;
  }

  static DriverRequestInfo _parseRequest(Object? value) {
    final row = _map(value);
    final vehicle = _map(row?['vehicle']);
    final report = _map(row?['issue_report']);
    final id = _positiveInt(row?['id']);
    final vehicleId = _positiveInt(vehicle?['id']);
    final reportId = _positiveInt(report?['id']);
    final status = _nonempty(row?['status']);
    final lat = _coordinate(row?['breakdown_latitude'], -90, 90);
    final lon = _coordinate(row?['breakdown_longitude'], -180, 180);
    final address = row?['breakdown_address'];
    final placeLabel = _readPlaceLabel(row?['breakdown_place_label']);
    final notes = row?['driver_notes'];
    final historyData = row?['status_history'];
    final assistanceType = row?['assistance_type'];
    final eligible = row?['payment_eligible'];
    final rawPaymentStatus = row?['payment_status'];
    if (rawPaymentStatus != null &&
        (rawPaymentStatus is! String ||
            !{'pending', 'paid', 'no_charge', 'unavailable'}.contains(rawPaymentStatus) ||
            (status != 'completed' && rawPaymentStatus != 'unavailable') ||
            (rawPaymentStatus == 'paid' && eligible == true) ||
            (rawPaymentStatus == 'no_charge' && eligible == true))) {
      throw const ApiException('The payment status could not be verified.');
    }

    final chargeValue = row?['final_service_charge'];
    final rawRevision = row?['service_charge_revision'];
    final rawCurrency = row?['service_charge_currency'];
    final rawSummary = row?['work_summary'];
    // Previous fixtures and old historical responses may omit these fields.
    // A populated amount, however, requires the full financial snapshot.
    final String? charge;
    final int revision;
    final String? currency;
    final String summary;
    if (chargeValue == null) {
      charge = null;
      revision = rawRevision == null
          ? 0
          : rawRevision is int
          ? rawRevision
          : -1;
      currency = rawCurrency == null
          ? null
          : rawCurrency is String
          ? rawCurrency
          : '';
      summary = rawSummary == null
          ? ''
          : rawSummary is String
          ? rawSummary
          : '';
      if (revision != 0 || currency != null || summary.isNotEmpty) {
        throw const ApiException('The service charge could not be verified.');
      }
    } else {
      if (chargeValue is! String ||
          !_validCharge(chargeValue) ||
          rawRevision is! int ||
          rawRevision < 1 ||
          rawCurrency != 'LKR' ||
          rawSummary is! String ||
          rawSummary.trim().isEmpty ||
          rawSummary.length > 2000 ||
          (status != 'awaiting_driver_confirmation' && status != 'completed')) {
        throw const ApiException('The service charge could not be verified.');
      }
      charge = chargeValue;
      revision = rawRevision;
      currency = 'LKR';
      summary = rawSummary;
    }

    if (id == null ||
        vehicleId == null ||
        reportId == null ||
        status == null ||
        lat == null ||
        lon == null ||
        address is! String ||
        notes is! String ||
        historyData is! List ||
        eligible is! bool ||
        (assistanceType != null &&
            assistanceType != 'assessment' &&
            assistanceType != 'recovery')) {
      throw const ApiException('The request details could not be verified.');
    }

    final events = <DriverRequestEvent>[];
    for (final item in historyData) {
      final event = _map(item);
      final eventStatus = _nonempty(event?['status']);
      final eventNote = event?['note'];
      if (_positiveInt(event?['id']) == null ||
          eventStatus == null ||
          eventNote is! String) {
        throw const ApiException('The request history could not be verified.');
      }
      events.add(
        DriverRequestEvent(
          status: eventStatus,
          label:
              _nonempty(event?['status_display']) ?? _labelStatus(eventStatus),
          note: eventNote,
          timestamp: _date(event?['created_at']),
        ),
      );
    }

    DriverRequestProvider? provider;
    if (row?['accepted_provider'] != null) {
      final data = _map(row?['accepted_provider']);
      if (_positiveInt(data?['id']) == null ||
          _nonempty(data?['business_name']) == null) {
        throw const ApiException(
          'The accepted provider could not be verified.',
        );
      }
      provider = DriverRequestProvider(
        name: _nonempty(data?['business_name'])!,
        phone: _nonempty(data?['contact_number']) ?? '',
        area: _nonempty(data?['city_or_area']) ?? '',
        type: _nonempty(data?['provider_type_display']) ?? 'Service provider',
        address: _nonempty(data?['address']) ?? '',
        latitude: data?['latitude'] == null
            ? null
            : _coordinate(data?['latitude'], -90, 90),
        longitude: data?['longitude'] == null
            ? null
            : _coordinate(data?['longitude'], -180, 180),
        profileImageUrl: _photoUrl(data?['profile_image']),
      );
    }

    final registration = _nonempty(vehicle?['registration_number']);
    final make = _nonempty(vehicle?['make']);
    final model = _nonempty(vehicle?['model']);
    final vehicleName = [make, model].whereType<String>().join(' ');
    final vehicleLabel = [
      if (vehicleName.isNotEmpty) vehicleName,
      ?registration,
    ].join(' · ');

    final matching = row?['matching'] == null
        ? null
        : DriverMatchingInfo.fromJson(row!['matching']);

    if (matching?.canRetry == true &&
        (provider != null || (status != 'requested' && status != 'matched'))) {
      throw const ApiException('Provider-search status could not be verified.');
    }

    return DriverRequestInfo(
      id: id,
      vehicleId: vehicleId,
      reportId: reportId,
      vehicleLabel: vehicleLabel.isEmpty ? 'Vehicle #$vehicleId' : vehicleLabel,
      vehicleType: _nonempty(vehicle?['vehicle_type']),
      categoryName: _nonempty(row?['issue_category_name']) ?? 'Vehicle issue',
      issueDescription: _nonempty(report?['description']) ?? '',
      status: status,
      statusLabel: _nonempty(row?['status_display']) ?? _labelStatus(status),
      assistanceType: assistanceType as String?,
      urgency:
          _nonempty(row?['urgency_level_display']) ??
          _nonempty(row?['urgency_level']) ??
          'Not specified',
      address: address,
      breakdownPlaceLabel: placeLabel,
      latitude: lat,
      longitude: lon,
      driverNotes: notes,
      requestedAt: _date(row?['requested_at']),
      provider: provider,
      paymentEligible: eligible,
      paymentStatus: rawPaymentStatus as String?,
      finalServiceCharge: charge,
      serviceChargeCurrency: currency,
      serviceChargeRevision: revision,
      workSummary: summary,
      matching: matching,
      assignedMechanic: row?['assigned_mechanic'] == null
          ? null
          : DriverAssignedMechanic.fromJson(row!['assigned_mechanic']),
      history: List<DriverRequestEvent>.unmodifiable(events),
    );
  }

  static bool _validCharge(String text) {
    // DRF DecimalField(max_digits=10, decimal_places=2) emits a decimal
    // string with exactly two fractional digits by default.
    if (!RegExp(r'^\d{1,8}\.\d{2}$').hasMatch(text)) return false;
    final amount = double.tryParse(text);
    return amount != null &&
        amount.isFinite &&
        amount >= 0 &&
        amount <= 99999999.99;
  }

  static String? _readPlaceLabel(Object? value) {
    if (value == null) {
      return null;
    }
    if (value is! String ||
        RegExp(r'[\x00-\x1F\x7F-\x9F\u2028\u2029]').hasMatch(value) ||
        value.trim().runes.length > 500) {
      throw const ApiException('The request details could not be verified.');
    }

    final label = value.trim();
    return label.isEmpty ? null : label;
  }

  static String _labelStatus(String status) => status
      .split('_')
      .map(
        (word) => word.isEmpty
            ? word
            : '${word[0].toUpperCase()}${word.substring(1)}',
      )
      .join(' ');

  static Map<String, dynamic>? _map(Object? value) {
    if (value is! Map || value.keys.any((key) => key is! String)) {
      return null;
    }
    return value.cast<String, dynamic>();
  }

  static int? _positiveInt(Object? value) =>
      value is int && value > 0 ? value : null;

  static String? _nonempty(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  static double? _coordinate(Object? value, double min, double max) {
    if (value is! num && value is! String) {
      return null;
    }
    final number = double.tryParse(value.toString());
    if (number == null || !number.isFinite || number < min || number > max) {
      return null;
    }
    return number;
  }

  static String? _photoUrl(Object? value) {
    if (value == null || value == '') return null;
    if (value is! String || value.length > 2048) {
      throw const ApiException('The provider photo reference was invalid.');
    }
    return value;
  }

  static DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toLocal() : null;
}
