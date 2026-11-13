import 'dart:math';

import '../config/api_config.dart';
import '../models/vehicle_model.dart';
import 'api_client.dart';
import 'api_exception.dart';

typedef DiagnosticCategory = ({int id, String code, String name});

typedef DiagnosticQuestion = ({
  String id,
  String prompt,
  bool safetyCritical,
  Map<String, String> choices,
});

typedef DiagnosticQuestionnaire = ({
  int vehicleId,
  String vehicleType,
  String fuelType,
  String categoryCode,
  String version,
  String introduction,
  String safetyNotice,
  List<DiagnosticQuestion> questions,
});

typedef DiagnosticGuidance = ({
  String severity,
  String? outcome,
  String? action,
  String? warning,
});

typedef DiagnosticReport = ({
  int id,
  bool replayed,
  String? effectiveCategory,
  String? possibleFault,
  bool requiresAssistance,
  bool vehicleContextMatches,
});

typedef DiagnosticReply = ({
  int? status,
  String? code,
  String? notice,
  DiagnosticGuidance? guidance,
  DiagnosticReport? report,
  bool persistenceConfirmed,
  int? confirmedReportId,
  bool rejectedBeforeSave,
});

class DiagnosticDraft {
  DiagnosticDraft(
    this.questionnaire, {
    required Map<String, String> answers,
    required String description,
  }) : _body = Map<String, Object>.unmodifiable({
         'submission_id': _newUuid(),
         'questionnaire_version': questionnaire.version,
         'vehicle_id': questionnaire.vehicleId,
         'category_code': questionnaire.categoryCode,
         'answers': Map<String, String>.unmodifiable(answers),
         'description': description,
       });

  final DiagnosticQuestionnaire questionnaire;
  final Map<String, Object> _body;

  static String _newUuid() {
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

class DiagnosticService {
  DiagnosticService(this._api);

  final ApiClient _api;

  static const _answerValues = {'yes', 'no', 'unsure'};
  static const _severities = {'low', 'medium', 'high', 'emergency'};

  Future<List<DiagnosticCategory>> listCategories() async {
    final response = await _api.get(ApiConfig.diagnosticCategoriesEndpoint);
    final data = response.data;

    if (response.statusCode != 200 || data is! List) {
      throw _invalidResponse();
    }

    final categories = <DiagnosticCategory>[];
    final codes = <String>{};

    for (final item in data) {
      final row = _object(item);
      final id = _positiveInt(row?['id']);
      final code = _text(row?['code']);
      final name = _text(row?['name']);
      if (id == null ||
          code == null ||
          code.length > 64 ||
          name == null ||
          !codes.add(code)) {
        throw _invalidResponse();
      }

      categories.add((id: id, code: code, name: name));
    }

    return List<DiagnosticCategory>.unmodifiable(categories);
  }

  Future<DiagnosticQuestionnaire> getQuestionnaire(
    VehicleModel vehicle,
    DiagnosticCategory category,
  ) async {
    final response = await _api.get(
      ApiConfig.diagnosticQuestionsEndpoint,
      queryParameters: {
        'vehicle_id': vehicle.id,
        'category_code': category.code,
      },
    );
    final body = _object(response.data);
    final version = _text(body?['questionnaire_version']);
    final introduction = _text(body?['introduction'])?.trim();
    final safetyNotice = _text(body?['safety_notice'])?.trim();
    final items = body?['questions'];

    if (response.statusCode != 200 ||
        _positiveInt(body?['vehicle_id']) != vehicle.id ||
        _positiveInt(body?['issue_category_id']) != category.id ||
        body?['category_code'] != category.code ||
        version == null ||
        version.length > 32 ||
        introduction == null ||
        safetyNotice == null ||
        items is! List ||
        items.isEmpty ||
        items.length > 50) {
      throw _invalidResponse();
    }

    if (body?['vehicle_type'] != vehicle.vehicleType ||
        body?['fuel_type'] != vehicle.fuelType) {
      throw const ApiException(
        'The vehicle details changed. Reload vehicles before continuing.',
        statusCode: 409,
      );
    }

    final questions = <DiagnosticQuestion>[];
    final ids = <String>{};

    for (final item in items) {
      final row = _object(item);
      final id = _text(row?['id']);
      final prompt = _text(row?['prompt']);
      final safety = row?['safety_critical'];
      final options = row?['choices'];

      if (id == null ||
          id.length > 64 ||
          !ids.add(id) ||
          prompt == null ||
          safety is! bool ||
          options is! List ||
          options.length != _answerValues.length) {
        throw _invalidResponse();
      }

      final choices = <String, String>{};
      for (final option in options) {
        final choice = _object(option);
        final value = _text(choice?['value']);
        final label = _text(choice?['label']);

        if (value == null ||
            !_answerValues.contains(value) ||
            choices.containsKey(value) ||
            label == null) {
          throw _invalidResponse();
        }
        choices[value] = label;
      }

      questions.add((
        id: id,
        prompt: prompt,
        safetyCritical: safety,
        choices: Map<String, String>.unmodifiable(choices),
      ));
    }

    if (!questions.any((question) => question.safetyCritical)) {
      throw _invalidResponse();
    }

    return (
      vehicleId: vehicle.id,
      vehicleType: vehicle.vehicleType,
      fuelType: vehicle.fuelType,
      categoryCode: category.code,
      version: version,
      introduction: introduction,
      safetyNotice: safetyNotice,
      questions: List<DiagnosticQuestion>.unmodifiable(questions),
    );
  }

  Future<DiagnosticReply> submit(DiagnosticDraft draft) async {
    final response = await _api.postStructuredDiagnostics(draft._body);
    final status = response.statusCode;
    final root = _object(response.data);
    final code = _text(root?['code']);
    final id = _positiveInt(root?['issue_report_id']);
    final row = _object(root?['issue_report']);
    final snapshot = _object(row?['diagnostic_snapshot']);
    final q = draft.questionnaire;
    final replayed = root?['replayed'];

    final belongsToDraft =
        id != null &&
        _positiveInt(row?['id']) == id &&
        row?['submission_id'] == draft._body['submission_id'] &&
        _positiveInt(_object(row?['vehicle'])?['id']) == q.vehicleId &&
        snapshot?['questionnaire_version'] == q.version &&
        snapshot?['reported_category_code'] == q.categoryCode;

    final fullResponseStatus = status == 200 || status == 201;
    final fullSaveConfirmed =
        belongsToDraft &&
        ((status == 201 && replayed == false) ||
            (status == 200 && replayed == true));

    final savedWithoutDetails =
        status == 503 &&
        code == 'saved_report_response_unavailable' &&
        id != null &&
        replayed is bool &&
        root?['issue_report'] == null;

    final confirmed =
        root?['persistence_confirmed'] == true &&
        (fullSaveConfirmed || savedWithoutDetails);

    final guidance = fullResponseStatus
        ? (belongsToDraft ? _guidance(row) : null)
        : _guidance(root?['preliminary_guidance']);

    final requiresAssistance = row?['requires_assistance'];
    DiagnosticReport? report;

    if (confirmed &&
        fullSaveConfirmed &&
        guidance != null &&
        requiresAssistance is bool) {
      final references = _object(snapshot?['accepted_references']);
      report = (
        id: id,
        replayed: replayed == true,
        effectiveCategory:
            _text(_object(references?['effective_category'])?['name']) ??
            _text(_object(row?['issue_category'])?['name']),
        possibleFault:
            _text(_object(references?['possible_fault_area'])?['name']) ??
            _text(_object(row?['possible_fault_area'])?['name']),
        requiresAssistance: requiresAssistance,
        vehicleContextMatches:
            snapshot?['vehicle_type_at_evaluation'] == q.vehicleType &&
            snapshot?['fuel_type_at_evaluation'] == q.fuelType,
      );
    }

    final rejectedBeforeSave =
        root?['persistence_confirmed'] == false &&
        ((status == 400 &&
                (code == 'invalid_request' ||
                    code == 'invalid_questionnaire')) ||
            (status == 409 && code == 'invalid_questionnaire') ||
            (status == 404 &&
                (code == 'vehicle_unavailable' ||
                    code == 'category_unavailable')));

    return (
      status: status,
      code: code,
      notice: _text(root?['safety_notice']),
      guidance: guidance,
      report: report,
      persistenceConfirmed: confirmed,
      confirmedReportId: confirmed ? id : null,
      rejectedBeforeSave: rejectedBeforeSave,
    );
  }

  static DiagnosticGuidance? _guidance(Object? data) {
    final row = _object(data);
    final severity = _text(row?['severity_level']);
    if (severity == null || !_severities.contains(severity)) return null;

    return (
      severity: severity,
      outcome: _text(row?['troubleshooting_result']),
      action: _text(row?['recommended_action']),
      warning: _text(row?['safety_warning']),
    );
  }

  static Map<String, dynamic>? _object(Object? value) =>
      value is Map<String, dynamic> ? value : null;

  static int? _positiveInt(Object? value) =>
      value is int && value > 0 ? value : null;

  static String? _text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;

  static ApiException _invalidResponse() => const ApiException(
    'The diagnostic information could not be read safely.',
  );
}
