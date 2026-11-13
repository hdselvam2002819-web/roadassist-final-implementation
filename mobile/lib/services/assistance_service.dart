import 'dart:math';

import '../config/api_config.dart';
import 'api_client.dart';
import 'api_exception.dart';

String? _normalisePlaceLabel(String? value) {
  if (value == null) {
    return null;
  }
  if (RegExp(r'[\x00-\x1F\x7F-\x9F\u2028\u2029]').hasMatch(value)) {
    throw ArgumentError('Supply a single-line place label.');
  }

  final label = value.trim();
  if (label.runes.length > 500) {
    throw ArgumentError('The selected place label is too long.');
  }
  return label.isEmpty ? null : label;
}

// This layer contains no GPS, widgets, account data cache, or automatic POST
// retry. An authenticated screen owns each draft for exactly one account scope.

enum SkipSaveState {
  saved,
  confirmedNeedsRecovery,
  authenticationRequired,
  rejected,
  uncertain,
}

enum AssistanceSendState { created, rejected, uncertain }

enum AssistanceEligibility { eligible, activeRequest, paymentRequired }

typedef SavedSkipReport = ({int id, bool replayed});

typedef DriverAssistanceRequest = ({
  int id,
  int vehicleId,
  int issueReportId,
  String status,
  String assistanceType,
  double latitude,
  double longitude,
  String address,
});

typedef SkipSaveResult = ({
  SkipSaveState state,
  SavedSkipReport? report,
  int? confirmedReportId,
});

typedef AssistanceSendResult = ({
  AssistanceSendState state,
  DriverAssistanceRequest? request,
  int? matchCount,
});

/// One immutable skip submission. Reuse this SAME instance following a timeout.
class SkippedReportDraft {
  SkippedReportDraft({
    required this.vehicleId,
    required this.categoryCode,
    required String description,
  }) : description = description.trim(),
       submissionId = _uuidV4() {
    if (vehicleId <= 0 ||
        categoryCode.trim().isEmpty ||
        categoryCode.length > 64 ||
        this.description.isEmpty ||
        this.description.length > 4000) {
      throw ArgumentError('Enter a valid vehicle, problem and description.');
    }
    _payload = Map<String, Object>.unmodifiable({
      'submission_id': submissionId,
      'vehicle_id': vehicleId,
      'category_code': categoryCode,
      'description': this.description,
    });
  }

  final int vehicleId;
  final String categoryCode;
  final String description;
  final String submissionId;
  late final Map<String, Object> _payload;
  bool _sending = false;

  static String _uuidV4() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}

/// Frozen request body. Its POST is one-shot, even on network failure.
/// Never create another attempt automatically after an uncertain outcome.
class AssistanceRequestAttempt {
  AssistanceRequestAttempt({
    required this.issueReportId,
    required this.vehicleId,
    required double latitude,
    required double longitude,
    required this.assistanceType,
    required String breakdownAddress,
    required String driverNotes,
    String? breakdownPlaceLabel,
    this.urgencyLevel = 'medium',
  }) : latitude = latitude,
       longitude = longitude,
       breakdownAddress = breakdownAddress.trim(),
       breakdownPlaceLabel = _normalisePlaceLabel(breakdownPlaceLabel),
       driverNotes = driverNotes.trim() {
    if (issueReportId <= 0 ||
        vehicleId <= 0 ||
        !latitude.isFinite ||
        latitude < -90 ||
        latitude > 90 ||
        !longitude.isFinite ||
        longitude < -180 ||
        longitude > 180 ||
        !{'assessment', 'recovery'}.contains(assistanceType) ||
        !{'low', 'medium', 'high', 'emergency'}.contains(urgencyLevel) ||
        this.breakdownAddress.length > 500 ||
        this.driverNotes.length > 4000) {
      throw ArgumentError('The assistance request information is invalid.');
    }
    _payload = Map<String, Object>.unmodifiable({
      'issue_report_id': issueReportId,
      'breakdown_address': this.breakdownAddress,
      if (this.breakdownPlaceLabel != null)
        'breakdown_place_label': this.breakdownPlaceLabel!,
      'breakdown_latitude': latitude.toStringAsFixed(6),
      'breakdown_longitude': longitude.toStringAsFixed(6),
      'urgency_level': urgencyLevel,
      'assistance_type': assistanceType,
      'driver_notes': this.driverNotes,
    });
  }

  final int issueReportId;
  final int vehicleId;
  final double latitude;
  final double longitude;
  final String assistanceType;
  final String breakdownAddress;
  final String? breakdownPlaceLabel;
  final String driverNotes;
  final String urgencyLevel;
  late final Map<String, Object> _payload;
  bool _attempted = false;

  bool get hasBeenSent => _attempted;
}

class AssistanceService {
  AssistanceService(this._api);

  final ApiClient _api;

  /// Read-only eligibility check using the existing Django policy.
  /// Does not create a report or assistance request.
  Future<AssistanceEligibility> checkEligibility() async {
    final response = await _api.get(ApiConfig.assistanceEligibilityEndpoint);

    if (response.statusCode != 200) {
      throw ApiException(
        'Could not verify assistance eligibility.',
        statusCode: response.statusCode,
      );
    }

    final root = _object(response.data);
    final eligible = root?['eligible'];
    final reason = root?['reason'];

    if (eligible == true && reason == 'eligible') {
      return AssistanceEligibility.eligible;
    }

    if (eligible == false && reason == 'active_request') {
      return AssistanceEligibility.activeRequest;
    }

    if (eligible == false && reason == 'payment_required') {
      return AssistanceEligibility.paymentRequired;
    }

    throw const ApiException(
      'Assistance eligibility could not be verified safely.',
    );
  }

  /// A protected, Driver-only GET. Existing ApiClient renewal applies.
  /// No report or assistance request is created here.
  Future<void> checkSubmissionSession() async {
    final response = await _api.get(ApiConfig.diagnosticCategoriesEndpoint);
    if (response.statusCode != 200 || response.data is! List) {
      throw const ApiException(
        'Your sign-in could not be checked before submission.',
      );
    }
  }

  /// A timeout is *not* evidence that the report was rejected. The caller may
  /// retry only using this SAME immutable draft and UUID; Django replays it.
  Future<SkipSaveResult> saveSkippedReport(SkippedReportDraft draft) async {
    if (draft._sending) {
      throw StateError('This skipped report is already being submitted.');
    }
    draft._sending = true;
    try {
      final response = await _api.postSkippedDiagnostics(draft._payload);
      final status = response.statusCode;
      final root = _object(response.data);
      final id = _positiveInt(root?['issue_report_id']);
      final replayed = root?['replayed'];

      if (status == 401) {
        return (
          state: SkipSaveState.authenticationRequired,
          report: null,
          confirmedReportId: null,
        );
      }

      if (status == 503 &&
          root?['code'] == 'saved_report_response_unavailable' &&
          root?['persistence_confirmed'] == true &&
          id != null &&
          replayed is bool &&
          root?['issue_report'] == null) {
        return (
          state: SkipSaveState.confirmedNeedsRecovery,
          report: null,
          confirmedReportId: id,
        );
      }

      if ((status == 200 || status == 201) &&
          root?['persistence_confirmed'] == true &&
          id != null &&
          replayed == (status == 200)) {
        final row = _object(root?['issue_report']);
        final snapshot = _object(row?['diagnostic_snapshot']);
        final vehicle = _object(row?['vehicle']);
        final category = _object(row?['issue_category']);
        final references = _object(snapshot?['accepted_references']);
        final effectiveCategory = _object(references?['effective_category']);
        final categoryId = _positiveInt(category?['id']);

        if (_positiveInt(row?['id']) == id &&
            row?['submission_id'] == draft.submissionId &&
            _positiveInt(vehicle?['id']) == draft.vehicleId &&
            categoryId != null &&
            _positiveInt(effectiveCategory?['id']) == categoryId &&
            effectiveCategory?['code'] == draft.categoryCode &&
            snapshot?['effective_category_code'] == draft.categoryCode &&
            row?['troubleshooting_status'] == 'skipped' &&
            row?['possible_fault_area'] == null &&
            snapshot?['troubleshooting_mode'] == 'skipped' &&
            snapshot?['safety_screening_performed'] == false &&
            snapshot?['answers'] == null &&
            snapshot?['reported_category_code'] == draft.categoryCode) {
          return (
            state: SkipSaveState.saved,
            report: (id: id, replayed: replayed == true),
            confirmedReportId: id,
          );
        }
      }

      if ({400, 403, 404, 409}.contains(status) &&
          root?['persistence_confirmed'] != true) {
        return (
          state: SkipSaveState.rejected,
          report: null,
          confirmedReportId: null,
        );
      }

      return (
        state: SkipSaveState.uncertain,
        report: null,
        confirmedReportId: null,
      );
    } on ApiException catch (error) {
      return (
        state: switch (error.statusCode) {
          401 => SkipSaveState.authenticationRequired,
          400 || 403 || 404 || 409 => SkipSaveState.rejected,
          _ => SkipSaveState.uncertain,
        },
        report: null,
        confirmedReportId: null,
      );
    } finally {
      draft._sending = false;
    }
  }

  /// A request-creation POST is deliberately never retried automatically.
  /// Backend does not support a request-creation idempotency key yet.
  Future<AssistanceSendResult> createAssistance(
    AssistanceRequestAttempt attempt,
  ) async {
    if (attempt._attempted) {
      throw StateError(
        'This assistance request was already attempted. Check My Requests '
        'instead of sending it again.',
      );
    }
    attempt._attempted = true; // Set BEFORE the first await: single-flight.

    try {
      final response = await _api.post(
        ApiConfig.serviceRequestsEndpoint,
        data: attempt._payload,
      );
      final root = _object(response.data);
      final request = _parseRequest(root?['service_request']);
      final matchCount = root?['match_count'];
      if (response.statusCode == 201 &&
          request != null &&
          request.issueReportId == attempt.issueReportId &&
          request.vehicleId == attempt.vehicleId &&
          request.assistanceType == attempt.assistanceType &&
          _sameCoordinate(request.latitude, attempt.latitude) &&
          _sameCoordinate(request.longitude, attempt.longitude) &&
          matchCount is int &&
          matchCount >= 0) {
        return (
          state: AssistanceSendState.created,
          request: request,
          matchCount: matchCount,
        );
      }
      return (
        state: AssistanceSendState.uncertain,
        request: null,
        matchCount: null,
      );
    } on ApiException catch (error) {
      return (
        state: {400, 401, 403, 404, 409}.contains(error.statusCode)
            ? AssistanceSendState.rejected
            : AssistanceSendState.uncertain,
        request: null,
        matchCount: null,
      );
    }
  }

  Future<List<DriverAssistanceRequest>> listDriverRequests() async {
    final response = await _api.get(ApiConfig.serviceRequestsEndpoint);
    if (response.statusCode != 200) {
      throw const ApiException('Could not verify assistance requests.');
    }
    final data = response.data;
    final rows = data is List ? data : _object(data)?['results'];
    if (rows is! List) {
      throw const ApiException('The assistance request list is invalid.');
    }
    final requests = <DriverAssistanceRequest>[];
    for (final value in rows) {
      final request = _parseRequest(value);
      if (request == null) {
        throw const ApiException('The assistance request list is invalid.');
      }
      requests.add(request);
    }
    return List<DriverAssistanceRequest>.unmodifiable(requests);
  }

  /// Read-only reconciliation. An empty list is NOT permission to resend:
  /// an earlier timed-out POST could still be processing on the server.
  Future<DriverAssistanceRequest?> findCreatedAssistance(
    AssistanceRequestAttempt attempt,
  ) async {
    final requests = await listDriverRequests();
    for (final request in requests) {
      if (request.issueReportId == attempt.issueReportId &&
          request.vehicleId == attempt.vehicleId &&
          request.assistanceType == attempt.assistanceType &&
          _sameCoordinate(request.latitude, attempt.latitude) &&
          _sameCoordinate(request.longitude, attempt.longitude)) {
        return request;
      }
    }
    return null;
  }

  static bool _sameCoordinate(double a, double b) =>
      a.toStringAsFixed(6) == b.toStringAsFixed(6);

  static DriverAssistanceRequest? _parseRequest(Object? value) {
    final row = _object(value);
    final issueReport = _object(row?['issue_report']);
    final vehicle = _object(row?['vehicle']);
    final id = _positiveInt(row?['id']);
    final vehicleId = _positiveInt(vehicle?['id']);
    final issueReportId = _positiveInt(issueReport?['id']);
    final status = _text(row?['status']);
    final assistanceType = _text(row?['assistance_type']);
    final latitude = _coordinate(row?['breakdown_latitude'], -90, 90);
    final longitude = _coordinate(row?['breakdown_longitude'], -180, 180);
    final address = row?['breakdown_address'];

    if (id == null ||
        vehicleId == null ||
        issueReportId == null ||
        status == null ||
        assistanceType == null ||
        !{'assessment', 'recovery'}.contains(assistanceType) ||
        latitude == null ||
        longitude == null ||
        address is! String) {
      return null;
    }
    return (
      id: id,
      vehicleId: vehicleId,
      issueReportId: issueReportId,
      status: status,
      assistanceType: assistanceType,
      latitude: latitude,
      longitude: longitude,
      address: address,
    );
  }

  static Map<String, dynamic>? _object(Object? value) {
    if (value is! Map || value.keys.any((key) => key is! String)) {
      return null;
    }
    return value.cast<String, dynamic>();
  }

  static int? _positiveInt(Object? value) =>
      value is int && value > 0 ? value : null;

  static String? _text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;

  static double? _coordinate(Object? value, double min, double max) {
    if (value is! num && value is! String) return null;
    final number = double.tryParse(value.toString());
    if (number == null || !number.isFinite || number < min || number > max) {
      return null;
    }
    return number;
  }
}
