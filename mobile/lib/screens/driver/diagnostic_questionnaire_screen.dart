import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/vehicle_model.dart';
import '../../services/api_exception.dart';
import '../../services/assistance_service.dart';
import '../../services/driver_requests_service.dart';
import '../../services/driver_location_service.dart';
import 'driver_assistance_flow.dart';
import '../../services/diagnostic_service.dart';
import '../../services/vehicle_service.dart';
import '../../state/session_controller.dart';

enum _ReportPath { choose, guidance, directAssistance }

class DiagnosticQuestionnaireScreen extends StatefulWidget {
  const DiagnosticQuestionnaireScreen({
    required this.scope,
    required this.visible,
    required this.onBackToHome,
    this.onOpenMyRequests,
    this.onOpenMyRequestsTab,
    super.key,
  });

  final ProfileAccountScope scope;
  final bool visible;
  final VoidCallback onBackToHome;
  final VoidCallback? onOpenMyRequests;
  final ValueChanged<int>? onOpenMyRequestsTab;

  @override
  State<DiagnosticQuestionnaireScreen> createState() =>
      _DiagnosticQuestionnaireScreenState();
}

class _DiagnosticQuestionnaireScreenState
    extends State<DiagnosticQuestionnaireScreen> {
  static const _safePlace =
      'Use RoadAssist only when you are stopped somewhere safe.';
  static const _useObservations =
      'Answer about this incident using what you have already observed.';
  static const _doNotTest =
      'Do not restart, drive, dismantle, touch fluids or inspect unsafe '
      'components to obtain an answer.';
  static const _chooseUnsure = 'Choose Not sure when uncertain.';
  static const _immediateDanger =
      'If there is immediate danger, prioritize personal safety and '
      'contact local emergency services.';

  static const _basicNotice =
      '$_safePlace $_useObservations $_doNotTest $_chooseUnsure $_immediateDanger';

  final _description = TextEditingController();
  final _answers = <String, String>{};
  late final ProfileAccountScope _origin;

  List<VehicleModel>? _vehicles;
  VehicleModel? _vehicle;
  List<DiagnosticCategory>? _categories;
  DiagnosticCategory? _category;
  DiagnosticQuestionnaire? _questionnaire;
  _ReportPath _reportPath = _ReportPath.choose;
  DiagnosticDraft? _draft;
  DiagnosticReport? _report;
  int? _confirmedReportId;
  DiagnosticGuidance? _guidance;
  DiagnosticGuidance? _previousEmergency;
  String? _notice;
  String? _message;
  int _savedFeedbackVersion = 0;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>?
  _savedFeedbackController;
  bool _diagnosticBusy = false;
  Object? _eligibilityOperation;
  AssistanceEligibility? _assistanceBlock;
  bool _eligibilityRetry = false;

  bool get _busy => _diagnosticBusy || _eligibilityOperation != null;
  bool _mayHaveSaved = false;
  bool _renewBeforeRetry = false;
  bool _retryBlocked = false;
  bool _reloadRequired = false;
  bool _confirmDiscardAnswers = false;
  bool _assistanceOpen = false;
  int? _assistanceSavedReportId;
  final _assistanceFlowKey = GlobalKey<DriverAssistanceFlowState>();

  bool get _current {
    if (!mounted || !identical(widget.scope, _origin)) return false;
    final session = context.read<SessionController>();
    return session.isProfileAccountScopeCurrent(_origin) &&
        session.currentUser?.role == 'driver';
  }

  bool get _canAct => _current && widget.visible && !_busy;

  DiagnosticService get _diagnostics => context.read<DiagnosticService>();

  @override
  void initState() {
    super.initState();
    _origin = widget.scope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_canAct) unawaited(_loadVehicles());
    });
  }

  void _showTop() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current && widget.visible) {
        final position = Scrollable.maybeOf(context)?.position;
        if (position != null && position.hasContentDimensions) {
          position.jumpTo(position.minScrollExtent);
        }
      }
    });
  }

  Future<void> _run(Future<void> Function() work) async {
    if (!_canAct) return;

    setState(() {
      _diagnosticBusy = true;
      _message = null;
    });

    try {
      await work();
    } on ApiException catch (error) {
      if (!_current) return;
      setState(() {
        _message = switch (error.statusCode) {
          401 => 'Your sign-in could not be renewed. Please sign in again.',
          403 => 'Only an authorized Driver can use troubleshooting.',
          404 =>
            'This vehicle or category is no longer available. Start again.',
          409 => 'The vehicle or questionnaire changed. Start again.',
          _ => 'Could not load diagnostic information. Check your connection and retry.',
        };
      });
    } on Exception {
      if (_current) {
        setState(
          () => _message = 'Could not load diagnostic information safely.',
        );
      }
    } finally {
      if (_current) {
        setState(() => _diagnosticBusy = false);
        _showTop();
      }
    }
  }

  void _clearQuestionnaire() {
    _clearAssistanceEligibility();
    _category = null;
    _questionnaire = null;
    _reportPath = _ReportPath.choose;
    _answers.clear();
    _description.clear();
    _reloadRequired = false;
  }

  @override
  void didUpdateWidget(covariant DiagnosticQuestionnaireScreen oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!widget.visible || !identical(oldWidget.scope, widget.scope)) {
      _clearAssistanceEligibility();
      _clearSavedFeedback();
      _confirmDiscardAnswers = false;
    }
  }

  void _clearSavedFeedback() {
    // Invalidate queued post-frame notifications if the Driver navigates away.
    _savedFeedbackVersion++;
    final previous = _savedFeedbackController;
    _savedFeedbackController = null;
    previous?.close();
  }

  // _acceptReply runs inside setState; show the SnackBar after that frame.
  // This is temporary feedback, never a replacement for safety guidance.
  void _showSavedFeedback(String message) {
    _clearSavedFeedback();
    if (!widget.visible) return;
    final version = _savedFeedbackVersion;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current || !widget.visible || version != _savedFeedbackVersion) {
        return;
      }

      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      final controller = messenger.showSnackBar(
        SnackBar(
          key: const Key('diagnostic_saved_feedback'),
          duration: const Duration(seconds: 3),
          persist: false,
          behavior: SnackBarBehavior.floating,
          // No close action: this dismisses automatically even if Android
          // accessibility navigation is enabled.
          content: Row(
            children: [
              const Icon(Icons.check_circle_outline, color: Colors.white),
              const SizedBox(width: 10),
              Expanded(child: Text(message)),
            ],
          ),
        ),
      );
      _savedFeedbackController = controller;
      unawaited(
        controller.closed.then((_) {
          if (identical(_savedFeedbackController, controller)) {
            _savedFeedbackController = null;
          }
        }),
      );
    });
  }

  Future<void> _loadVehicles() {
    if (_draft != null) return Future<void>.value();

    return _run(() async {
      final service = context.read<VehicleService>();

      setState(() {
        _vehicles = null;
        _vehicle = null;
        _categories = null;
        _clearQuestionnaire();
        _clearSavedFeedback();
        _report = null;
        _confirmedReportId = null;
        _guidance = null;
        _previousEmergency = null;
        _notice = null;
        _mayHaveSaved = false;
        _renewBeforeRetry = false;
        _retryBlocked = false;
        _assistanceOpen = false;
        _assistanceSavedReportId = null;
      });

      final vehicles = await service.listVehicles();
      if (_current) {
        setState(() => _vehicles = vehicles.where((v) => v.isActive).toList());
      }
    });
  }

  Future<void> _selectVehicle(VehicleModel vehicle) {
    return _run(() async {
      final service = _diagnostics;

      setState(() {
        _vehicle = vehicle;
        _categories = null;
        _clearQuestionnaire();
      });

      final categories = await service.listCategories();
      if (_current) setState(() => _categories = categories);
    });
  }

  // Choosing a category must not begin troubleshooting automatically.
  void _selectCategory(DiagnosticCategory category) {
    if (!_canAct || _vehicle == null) return;

    setState(() {
      _clearQuestionnaire();
      _category = category;
      _message = null;
    });
    _showTop();
  }

  Future<void> _loadSelectedQuestionnaire() {
    final vehicle = _vehicle;
    final category = _category;
    if (!_canAct ||
        vehicle == null ||
        category == null ||
        _reportPath != _ReportPath.guidance) {
      return Future<void>.value();
    }

    return _run(() async {
      final questions = await _diagnostics.getQuestionnaire(vehicle, category);
      if (_current && _reportPath == _ReportPath.guidance) {
        setState(() => _questionnaire = questions);
      }
    });
  }

  void _chooseGuidance() {
    if (!_canAct || _category == null || _reportPath != _ReportPath.choose) {
      return;
    }

    setState(() {
      _clearAssistanceEligibility();
      _reportPath = _ReportPath.guidance;
      _questionnaire = null;
      _message = null;
    });
    unawaited(_loadSelectedQuestionnaire());
  }

  Future<void> _chooseDirectAssistance() async {
    final vehicle = _vehicle;
    final category = _category;

    if (!_canAct ||
        vehicle == null ||
        category == null ||
        _reportPath != _ReportPath.choose ||
        _hasProtectedDiagnosticState) {
      return;
    }

    if (!await _checkAssistanceEligibility()) return;

    if (!_canAct ||
        _assistanceOpen ||
        !identical(_vehicle, vehicle) ||
        !identical(_category, category) ||
        _reportPath != _ReportPath.choose ||
        _hasProtectedDiagnosticState) {
      return;
    }

    setState(() {
      _reportPath = _ReportPath.directAssistance;
      _questionnaire = null;
      _message = null;
    });
    _showTop();
  }

  Iterable<DiagnosticQuestion> _safety(DiagnosticQuestionnaire q) =>
      q.questions.where((question) => question.safetyCritical);

  bool _early(DiagnosticQuestionnaire q) =>
      _safety(q).any((question) => _answers[question.id] == 'yes');

  bool _allSafetyAnswered(DiagnosticQuestionnaire q) =>
      _safety(q).every((question) => _answers.containsKey(question.id));

  void _clearAssistanceEligibility() {
    // Detach eligibility work only. Never release diagnostic work.
    _eligibilityOperation = null;
    _assistanceBlock = null;
    _eligibilityRetry = false;
  }

  Future<bool> _checkAssistanceEligibility() async {
    if (!_canAct) return false;

    final operation = Object();
    final vehicle = _vehicle;
    final category = _category;
    final report = _report;
    final path = _reportPath;

    bool ownsOperation() =>
        identical(_eligibilityOperation, operation) &&
        _current &&
        widget.visible &&
        !_assistanceOpen &&
        identical(_vehicle, vehicle) &&
        identical(_category, category) &&
        identical(_report, report) &&
        _reportPath == path;

    setState(() {
      _eligibilityOperation = operation;
      _assistanceBlock = null;
      _eligibilityRetry = false;
    });

    try {
      final result = await context.read<AssistanceService>().checkEligibility();

      if (!ownsOperation()) return false;

      if (result == AssistanceEligibility.eligible) {
        return true;
      }

      setState(() => _assistanceBlock = result);
      return false;
    } on Exception {
      if (ownsOperation()) {
        setState(() => _eligibilityRetry = true);
      }
      return false;
    } finally {
      if (mounted && identical(_eligibilityOperation, operation)) {
        setState(() => _eligibilityOperation = null);
        if (_current && widget.visible) {
          _showTop();
        }
      }
    }
  }

  void _retryAssistanceEligibility() {
    if (!_canAct || !_eligibilityRetry) return;

    if (_report != null) {
      unawaited(_openAssistance());
    } else {
      unawaited(_chooseDirectAssistance());
    }
  }

  Future<void> _openBlockedRequests() async {
    if (!_canAct || _assistanceBlock == null) return;
    final openTab = widget.onOpenMyRequestsTab;
    if (openTab == null) {
      widget.onOpenMyRequests?.call();
      return;
    }
    if (_assistanceBlock == AssistanceEligibility.paymentRequired) {
      openTab(2); // Completed unpaid jobs are shown under Done.
      return;
    }
    if (_assistanceBlock != AssistanceEligibility.activeRequest) return;

    final operation = Object();
    setState(() {
      _eligibilityOperation = operation;
      _message = null;
    });
    try {
      final requests = await context.read<DriverRequestsService>().listRequests();
      if (!_current || !widget.visible ||
          !identical(_eligibilityOperation, operation)) {
        return;
      }
      final tab = blockingRequestTabFromStatuses(
        requests.map((request) => request.status),
      );
      if (tab == null) {
        setState(() => _message =
            'Could not identify the current assistance request. '
            'Open My Requests from the bottom navigation to check it.');
        return;
      }
      openTab(tab);
    } on Exception {
      if (_current && widget.visible &&
          identical(_eligibilityOperation, operation)) {
        setState(() => _message =
            'Could not check which request tab to open. '
            'Check your connection and try again.');
      }
    } finally {
      if (mounted && identical(_eligibilityOperation, operation)) {
        setState(() => _eligibilityOperation = null);
      }
    }
  }

  Widget _assistanceEligibilityNotice() {
    final message = switch (_assistanceBlock) {
      AssistanceEligibility.activeRequest =>
        'You already have an assistance request in progress. '
            'Open My Requests to check it before starting another.',
      AssistanceEligibility.paymentRequired =>
        'A completed service still needs payment. Open My Requests to '
            'check its status and available payment options before '
            'starting another request.',
      _ =>
        'We could not check whether you can request assistance. '
            'Check your connection or sign-in and retry. '
            'This check did not send an assistance request.',
    };

    final blocked = _assistanceBlock == AssistanceEligibility.activeRequest ||
        _assistanceBlock == AssistanceEligibility.paymentRequired;
    final alertColor = Theme.of(context).colorScheme.error;

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Card(
        margin: EdgeInsets.zero,
        color: blocked ? const Color(0xFFFFF1F1) : null,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: blocked
              ? const BorderSide(color: Color(0xFFDC9A9A), width: 1.2)
              : BorderSide.none,
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      blocked ? Icons.warning_amber_rounded : Icons.info_outline,
                      color: blocked ? alertColor : null,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Semantics(
                      key: const Key(
                        'diagnostic_assistance_eligibility_notice',
                      ),
                      liveRegion: true,
                      child: Text(
                        message,
                        style: blocked
                            ? TextStyle(
                                color: alertColor,
                                fontWeight: FontWeight.w600,
                              )
                            : null,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_eligibilityRetry)
                OutlinedButton.icon(
                  key: const Key('diagnostic_retry_assistance_eligibility'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 48),
                  ),
                  onPressed: _canAct ? _retryAssistanceEligibility : null,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry eligibility check'),
                )
              else if (widget.onOpenMyRequests != null ||
                  widget.onOpenMyRequestsTab != null)
                FilledButton.icon(
                  key: const Key('diagnostic_eligibility_my_requests'),
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: _canAct
                      ? () => unawaited(_openBlockedRequests())
                      : null,
                  icon: const Icon(Icons.receipt_long_outlined),
                  label: const Text('Open My Requests'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _showValidation(String message) {
    setState(() => _message = message);
    _showTop();
  }

  Future<void> _submitNew(DiagnosticQuestionnaire q) async {
    if (!_canAct || _draft != null || _reloadRequired) return;

    final early = _early(q);
    if (!early && !_allSafetyAnswered(q)) {
      _showValidation(
        'Answer every safety question. Choose Not sure if uncertain.',
      );
      return;
    }

    var description = _description.text.trim();
    if (description.isEmpty && early) {
      description = 'A safety concern was reported in the questionnaire.';
    }
    if (description.isEmpty || description.runes.length > 4000) {
      _showValidation(
        'Enter a short description of what you noticed (up to 4,000 characters).',
      );
      return;
    }

    final draft = DiagnosticDraft(
      q,
      answers: _answers,
      description: description,
    );
    setState(() => _draft = draft);
    FocusScope.of(context).unfocus();
    await _sendDraft(draft);
  }

  String _saveUncertainMessage(String fallback) {
    if (_confirmedReportId == null) return fallback;
    return 'Full report details are still unavailable. '
        'Retry the same submission to recover them.';
  }

  Future<void> _sendDraft(DiagnosticDraft draft) {
    if (!identical(_draft, draft) || _retryBlocked) return Future<void>.value();

    return _run(() async {
      final service = _diagnostics;

      if (_renewBeforeRetry) {
        // A deliberate retry may first make a safe GET to renew sign-in.
        // If it fails or changes account scope, do not send the POST.
        await service.listCategories();
        if (!_current || !identical(_draft, draft)) return;
        _renewBeforeRetry = false;
      }

      try {
        final reply = await service.submit(draft);
        if (!_current || !identical(_draft, draft)) return;
        setState(() => _acceptReply(reply));
      } on ApiException catch (error) {
        if (!_current || !identical(_draft, draft)) return;
        setState(() {
          if (error.statusCode == 401) {
            _renewBeforeRetry = true;
            _message =
                'This attempt was not authorized. Retry the same submission '
                'to refresh your sign-in first.';
          } else {
            _mayHaveSaved = true;
            _message = _saveUncertainMessage(
              'The save could not be confirmed. Check your connection, '
              'then retry this same submission.',
            );
          }
        });
      } on Exception {
        if (!_current || !identical(_draft, draft)) return;
        setState(() {
          _mayHaveSaved = true;
          _message = _saveUncertainMessage(
            'The save could not be confirmed. Retry this same submission.',
          );
        });
      }
    });
  }

  void _acceptReply(DiagnosticReply reply) {
    final confirmedId = _confirmedReportId;
    final incomingId = reply.confirmedReportId;

    if (confirmedId != null &&
        incomingId != null &&
        incomingId != confirmedId) {
      _retryBlocked = true;
      _message =
          'The returned report does not match the confirmed report. '
          'Do not create a duplicate. Contact RoadAssist support.';
      return;
    }

    _confirmedReportId ??= incomingId;
    _notice = reply.notice ?? _notice;
    final guidance = reply.guidance;
    if (guidance != null) {
      _guidance = guidance;
      if (guidance.severity == 'emergency') _previousEmergency = guidance;
    }

    final report = reply.report;

    if (report != null) {
      _report = report;
      _draft = null;

      _showSavedFeedback(
        report.replayed
            ? 'Previously saved report recovered.'
            : 'Report saved.',
      );

      _message = report.vehicleContextMatches
          ? null
          : 'Vehicle details changed during troubleshooting. '
                'Review the safety guidance and repeat troubleshooting '
                'before continuing.';

      return;
    }

    if (reply.rejectedBeforeSave && !_mayHaveSaved) {
      _draft = null;
      _reloadRequired = reply.status == 404 || reply.status == 409;
      _message = _reloadRequired
          ? 'This questionnaire is no longer available as loaded. Start again.'
          : 'The questionnaire was rejected. Review your answers and description.';
      return;
    }

    // Once a save was uncertain, do not offer an edited/new UUID as a retry.
    _mayHaveSaved = true;
    _retryBlocked =
        reply.code == 'submission_conflict' ||
        reply.code == 'saved_submission_unavailable' ||
        reply.status == 403;
    _message = switch (reply.code) {
      'submission_conflict' || 'saved_submission_unavailable' =>
        'This submission cannot be recovered safely here. Do not create a '
            'duplicate. Contact RoadAssist support.',
      _ when reply.status == 403 =>
        'Driver access was denied. No assistance request was sent.',
      _ when _confirmedReportId != null =>
        'Full report details are unavailable. '
            'Retry the same submission to recover them.',
      _ when reply.status == 429 =>
        'Too many requests. Wait, then retry the same submission.',
      _ =>
        'The report could not be confirmed. Follow any safety guidance '
            'shown and retry the same submission when available.',
    };
  }

  Widget _button(String label, String id, VoidCallback? onPressed) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: OutlinedButton(
        key: Key(id),
        onPressed: _busy ? null : onPressed,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 48),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
        child: Text(label, textAlign: TextAlign.center),
      ),
    );
  }

  Widget _safetyLine(IconData icon, String text, {bool emphasize = false}) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(icon, size: 22, color: const Color(0xFF805519)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: emphasize
                  ? const TextStyle(fontWeight: FontWeight.w700)
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _safetyPanel(Set<String> notices) {
    final theme = Theme.of(context);

    return Card(
      key: const Key('diagnostic_safety_notice'),
      margin: EdgeInsets.zero,
      color: const Color(0xFFFFF2DA),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: Color(0xFFE5B45E), width: 1.3),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: DefaultTextStyle.merge(
          style: const TextStyle(color: Color(0xFF493920)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                child: Text(
                  'Safety first',
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: const Color(0xFF493920),
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              for (final notice in notices)
                if (notice == _basicNotice) ...[
                  _safetyLine(Icons.place_outlined, _safePlace),
                  _safetyLine(Icons.visibility_outlined, _useObservations),
                  _safetyLine(Icons.do_not_disturb_on_outlined, _doNotTest),
                  _safetyLine(Icons.help_outline, _chooseUnsure),
                  _safetyLine(
                    Icons.warning_amber_rounded,
                    _immediateDanger,
                    emphasize: true,
                  ),
                ] else
                  _safetyLine(Icons.info_outline, notice),
            ],
          ),
        ),
      ),
    );
  }

  Widget _question(DiagnosticQuestion question) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              question.safetyCritical
                  ? 'Safety question'
                  : 'Optional observation',
              style: theme.textTheme.labelLarge?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(question.prompt, style: theme.textTheme.titleMedium),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final choice in question.choices.entries)
                  ChoiceChip(
                    key: ValueKey('diagnostic_${question.id}_${choice.key}'),
                    label: Text(choice.value),
                    selected: _answers[question.id] == choice.key,
                    showCheckmark: true,
                    checkmarkColor: colors.onPrimaryContainer,
                    selectedColor: colors.primaryContainer,
                    labelStyle: TextStyle(
                      color: _answers[question.id] == choice.key
                          ? colors.onPrimaryContainer
                          : colors.onSurface,
                      fontWeight: _answers[question.id] == choice.key
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                    visualDensity: VisualDensity.standard,
                    onSelected: _busy
                        ? null
                        : (_) {
                            if (_canAct && _draft == null) {
                              setState(
                                () => _answers[question.id] = choice.key,
                              );
                            }
                          },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _guidanceSection(String label, String body) {
    final paragraphs = body
        .split(RegExp(r'\r?\n[ \t]*\r?\n'))
        .where((paragraph) => paragraph.trim().isNotEmpty);

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          for (final paragraph in paragraphs)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(paragraph),
            ),
        ],
      ),
    );
  }

  Widget _guidanceCard(DiagnosticGuidance guidance) {
    final theme = Theme.of(context);
    final emergency = guidance.severity == 'emergency';
    final colors = theme.colorScheme;
    final foreground = emergency ? colors.onErrorContainer : colors.onSurface;

    return Card(
      color: emergency ? colors.errorContainer : null,
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: foreground),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                liveRegion: emergency,
                child: Text(
                  switch (guidance.severity) {
                    'emergency' => 'Emergency',
                    'high' => 'High severity',
                    'medium' => 'Medium severity',
                    _ => 'Low severity',
                  },
                  key: ValueKey('diagnostic_severity_${guidance.severity}'),
                  style: theme.textTheme.titleLarge?.copyWith(
                    color: foreground,
                  ),
                ),
              ),
              if (!emergency && guidance.outcome != null)
                _guidanceSection('Possible issue', guidance.outcome!),
              if (guidance.action != null)
                _guidanceSection('Recommended action', guidance.action!),
              if (guidance.warning != null)
                _guidanceSection('Safety warning', guidance.warning!),
              if (emergency && guidance.outcome != null)
                _guidanceSection('Possible issue', guidance.outcome!),
              const SizedBox(height: 12),
              const Divider(),
              const Text(
                'Preliminary guidance only. This does not confirm it is safe to drive.',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stepHeading(int step, String title) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Semantics(
      header: true,
      label: 'Step $step. $title',
      excludeSemantics: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Text(
                '$step',
                style: theme.textTheme.titleMedium?.copyWith(
                  color: colors.onPrimaryContainer,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _vehicleSummary({
    required String registrationNumber,
    required String make,
    required String model,
    String? categoryName,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Card(
      margin: EdgeInsets.zero,
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.directions_car_outlined,
                size: 28,
                color: colors.primary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Selected vehicle', style: theme.textTheme.labelLarge),
                  const SizedBox(height: 4),
                  Text(
                    registrationNumber,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text('$make $model'),
                  if (categoryName != null) ...[
                    const SizedBox(height: 12),
                    const Divider(),
                    const SizedBox(height: 8),
                    Text('Problem category', style: theme.textTheme.labelLarge),
                    const SizedBox(height: 4),
                    Text(
                      categoryName,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openAssistance() async {
    final vehicle = _vehicle;
    final category = _category;

    if (!_canAct || _assistanceOpen || vehicle == null || category == null) {
      return;
    }

    final saved = _report;
    if (saved != null) {
      if (!saved.requiresAssistance ||
          !saved.vehicleContextMatches ||
          (_previousEmergency != null && _guidance?.severity != 'emergency')) {
        return;
      }

      if (!await _checkAssistanceEligibility()) return;

      if (!_canAct ||
          _assistanceOpen ||
          !identical(_vehicle, vehicle) ||
          !identical(_category, category) ||
          !identical(_report, saved)) {
        return;
      }
    } else if (_reportPath != _ReportPath.directAssistance ||
        _hasProtectedDiagnosticState) {
      // Direct assistance was checked at the initial choice.
      // Never use this route to bypass protected diagnostic state.
      return;
    }

    setState(() {
      _assistanceSavedReportId = saved?.id;
      _assistanceOpen = true;
      _message = null;
    });
    _showTop();
  }

  void _startAnotherAssistanceReport() {
    if (!_canAct || !_assistanceOpen || _draft != null) return;
    // Only a confirmed prior submission and an explicit successful backend
    // eligibility GET can invoke this callback. No new POST occurs here.
    unawaited(_loadVehicles());
  }

  void _closeAssistanceBeforeSend() {
    if (!_canAct || !_assistanceOpen) return;
    setState(() {
      _assistanceOpen = false;
      _assistanceSavedReportId = null;
      if (_report == null && _reportPath == _ReportPath.directAssistance) {
        _reportPath = _ReportPath.choose;
      }
    });
    _showTop();
  }

  bool get _hasProtectedDiagnosticState =>
      _draft != null ||
      _report != null ||
      _confirmedReportId != null ||
      _guidance != null ||
      _previousEmergency != null ||
      _mayHaveSaved ||
      _retryBlocked;

  void _handleBack() {
    // Includes mounted, originating account scope, visibility and !busy.
    if (!_canAct) return;

    FocusScope.of(context).unfocus();

    if (_assistanceOpen) {
      // Delegate Android system Back to the active form/send screen.
      // It decides whether a pending POST is safe to leave.
      _assistanceFlowKey.currentState?.handleBack();
      return;
    }

    if (_hasProtectedDiagnosticState) {
      // Do not reset a result, warning, or frozen retry payload.
      // The authenticated shell keeps this destination mounted offstage.
      widget.onBackToHome();
      return;
    }

    if (_confirmDiscardAnswers) {
      setState(() => _confirmDiscardAnswers = false);
      return;
    }

    if (_category != null) {
      if (_reportPath != _ReportPath.choose) {
        if (_answers.isNotEmpty || _description.text.trim().isNotEmpty) {
          setState(() => _confirmDiscardAnswers = true);
          _showTop();
        } else {
          _returnToChoice();
        }
      } else {
        _returnToCategories();
      }
      return;
    }

    if (_vehicle != null) {
      setState(() {
        _vehicle = null;
        _categories = null;
        _clearQuestionnaire();
        _message = null;
      });
      _showTop();
      return;
    }

    widget.onBackToHome();
  }

  void _returnToChoice() {
    if (!_canAct || _hasProtectedDiagnosticState || _category == null) {
      return;
    }

    setState(() {
      _clearAssistanceEligibility();
      _reportPath = _ReportPath.choose;
      _questionnaire = null;
      _answers.clear();
      _description.clear();
      _confirmDiscardAnswers = false;
      _message = null;
      // Keep the selected vehicle, category and loaded category list.
    });
    _showTop();
  }

  void _returnToCategories() {
    if (!_canAct || _hasProtectedDiagnosticState || _category == null) {
      return;
    }

    setState(() {
      _confirmDiscardAnswers = false;
      _clearQuestionnaire();
      _message = null;
      // Retain _vehicle and _categories. There is no new GET on Back.
    });
    _showTop();
  }

  Widget _discardAnswersPrompt() {
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Semantics(
        liveRegion: true,
        child: Column(
          key: const Key('diagnostic_discard_answers_prompt'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Discard your answers?',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            const Text(
              'Going back to your choices will clear your '
              'answers and description. Your selected vehicle and problem '
              'category will be kept.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              key: const Key('diagnostic_keep_editing'),
              onPressed: () {
                if (_canAct && _confirmDiscardAnswers) {
                  setState(() => _confirmDiscardAnswers = false);
                }
              },
              child: const Text('Keep editing'),
            ),
            _button('Discard answers', 'diagnostic_discard_answers', () {
              if (_confirmDiscardAnswers) _returnToChoice();
            }),
          ],
        ),
      ),
    );
  }

  List<Widget> _selectionContent() {
    final vehicles = _vehicles;
    final vehicle = _vehicle;
    final categories = _categories;
    final category = _category;
    final q = _questionnaire;

    if (_reloadRequired) {
      return [_button('Start again', 'diagnostic_restart', _loadVehicles)];
    }

    if (vehicles == null) {
      return [
        _button(
          'Retry loading vehicles',
          'diagnostic_retry_vehicles',
          _loadVehicles,
        ),
      ];
    }

    if (vehicle == null) {
      return [
        const SizedBox(height: 24),
        _stepHeading(1, 'Choose an active vehicle'),
        const SizedBox(height: 12),
        if (vehicles.isEmpty) ...[
          const Text('No active vehicles. Add or restore one in My Vehicles.'),
          _button(
            'Reload vehicles',
            'diagnostic_retry_vehicles',
            _loadVehicles,
          ),
        ],
        for (final item in vehicles)
          _button(
            '${item.registrationNumber} — ${item.make} ${item.model}',
            'diagnostic_vehicle_${item.id}',
            () => unawaited(_selectVehicle(item)),
          ),
      ];
    }

    if (category == null) {
      return [
        const SizedBox(height: 24),

        _vehicleSummary(
          registrationNumber: vehicle.registrationNumber,
          make: vehicle.make,
          model: vehicle.model,
        ),

        const SizedBox(height: 8),

        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('diagnostic_change_vehicle'),
            onPressed: _busy ? null : () => unawaited(_loadVehicles()),
            icon: const Icon(Icons.swap_horiz),
            label: const Text('Change vehicle'),
          ),
        ),

        const SizedBox(height: 20),

        _stepHeading(2, 'Choose the problem that best fits what you noticed'),

        const SizedBox(height: 8),
        if (categories == null || categories.isEmpty) ...[
          if (categories != null)
            const Text('No diagnostic categories are available right now.'),
          _button(
            'Reload categories',
            'diagnostic_retry_categories',
            () => unawaited(_selectVehicle(vehicle)),
          ),
        ],
        for (final item in categories ?? <DiagnosticCategory>[])
          _button(
            item.name,
            'diagnostic_category_${item.code}',
            () => _selectCategory(item),
          ),
      ];
    }

    if (_reportPath == _ReportPath.choose) {
      return [
        const SizedBox(height: 24),
        _vehicleSummary(
          registrationNumber: vehicle.registrationNumber,
          make: vehicle.make,
          model: vehicle.model,
          categoryName: category.name,
        ),
        const SizedBox(height: 20),
        _stepHeading(3, 'How would you like to continue?'),
        const SizedBox(height: 8),
        const Text('Troubleshooting is optional. Choose an option.'),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const Key('diagnostic_choose_direct_assistance'),
          onPressed: _canAct ? _chooseDirectAssistance : null,
          icon: const Icon(Icons.local_shipping_outlined),
          label: const Text('Request roadside assistance'),
        ),
        const SizedBox(height: 8),
        const Text(
          'Skip questions and prepare a request. '
          'No specific fault has been identified.',
        ),
        const SizedBox(height: 20),
        OutlinedButton.icon(
          key: const Key('diagnostic_choose_guidance'),
          onPressed: _canAct ? _chooseGuidance : null,
          icon: const Icon(Icons.fact_check_outlined),
          label: const Text('Get preliminary guidance'),
        ),
        const SizedBox(height: 8),
        const Text('Answer a few questions to identify a possible fault area.'),
        const SizedBox(height: 16),
        const Text(
          'Neither option confirms your vehicle is safe to drive. '
          'In immediate danger, contact local emergency services.',
        ),
      ];
    }

    if (_reportPath == _ReportPath.directAssistance) {
      return [
        const SizedBox(height: 24),
        _vehicleSummary(
          registrationNumber: vehicle.registrationNumber,
          make: vehicle.make,
          model: vehicle.model,
          categoryName: category.name,
        ),
        const SizedBox(height: 20),
        _stepHeading(4, 'Prepare assistance request'),
        const Text(
          'Troubleshooting was skipped. Matching uses your problem category; '
          'the specific fault is unknown.',
        ),
        const SizedBox(height: 12),
        const Text(
          'No report or request is sent until you review the breakdown pin '
          'and tap Send request.',
          key: Key('diagnostic_direct_not_submitted'),
        ),
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('diagnostic_open_direct_assistance_form'),
          onPressed: _canAct ? _openAssistance : null,
          child: const Text('Continue to assistance form'),
        ),
        _button('Back to choices', 'diagnostic_direct_back', _returnToChoice),
      ];
    }

    if (q == null) {
      return [
        _button(
          'Retry loading questions',
          'diagnostic_retry_questions',
          () => unawaited(_loadSelectedQuestionnaire()),
        ),
        _button('Start again', 'diagnostic_restart', _loadVehicles),
      ];
    }

    final early = _early(q);
    final showRoutine =
        !early &&
        _allSafetyAnswered(q) &&
        _safety(q).every((question) => _answers[question.id] == 'no');

    // Find the first safety question answered Yes.
    String? firstSafetyYesId;

    for (final question in _safety(q)) {
      if (_answers[question.id] == 'yes') {
        firstSafetyYesId = question.id;
        break;
      }
    }

    return [
      const SizedBox(height: 24),

      _vehicleSummary(
        registrationNumber: vehicle.registrationNumber,
        make: vehicle.make,
        model: vehicle.model,
        categoryName: category.name,
      ),

      const SizedBox(height: 20),

      _stepHeading(3, 'Answer the safety questions'),

      const SizedBox(height: 8),
      const Text(
        'If you answer Yes to a safety question, you can get '
        'safety guidance immediately without answering the '
        'remaining questions.',
      ),

      for (final question in _safety(q)) ...[
        _question(question),

        if (firstSafetyYesId == question.id) ...[
          const SizedBox(height: 12),

          Card(
            color: Theme.of(context).colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Safety concern reported',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                      fontWeight: FontWeight.bold,
                    ),
                  ),

                  const SizedBox(height: 8),

                  Text(
                    'You can get guidance now. The remaining '
                    'questions are optional, but you can still '
                    'report other concerns you already noticed.',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),

                  const SizedBox(height: 12),

                  FilledButton.icon(
                    key: const Key('diagnostic_early_submit'),
                    onPressed: _busy ? null : () => unawaited(_submitNew(q)),
                    icon: const Icon(Icons.shield_outlined),
                    label: const Text('Get safety guidance now'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
      if (showRoutine) ...[
        const SizedBox(height: 16),
        const Text('Other observations (optional)'),
        for (final question in q.questions.where((q) => !q.safetyCritical))
          _question(question),
      ],
      if (early) ...[
        const SizedBox(height: 16),
        const Text(
          'You reported a safety concern. You can get guidance now without '
          'answering the remaining questions.',
        ),
      ],
      const SizedBox(height: 16),
      TextField(
        key: const Key('diagnostic_description'),
        controller: _description,
        enabled: !_busy,
        maxLength: 4000,
        minLines: 2,
        maxLines: 4,
        decoration: InputDecoration(
          labelText: early ? 'Description (optional)' : 'What did you notice?',
        ),
      ),
      FilledButton(
        key: const Key('diagnostic_submit'),
        onPressed: _busy ? null : () => unawaited(_submitNew(q)),
        child: Text(early ? 'Get safety guidance' : 'Get preliminary guidance'),
      ),
      _button('Start again', 'diagnostic_restart', _loadVehicles),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    if (!session.isProfileAccountScopeCurrent(_origin) ||
        session.currentUser?.role != 'driver') {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final questionnaire = _questionnaire;
    final responseNotice = _notice?.trim();
    final safetyNotices = <String>{
      _basicNotice,
      if (questionnaire != null) questionnaire.safetyNotice,
      if (questionnaire != null) questionnaire.introduction,
      ?responseNotice,
    };
    final draft = _draft;
    final report = _report;
    final guidance = _guidance;
    final earlierEmergency = _previousEmergency;
    final hasGuidance = guidance != null || earlierEmergency != null;
    final unresolvedEmergency =
        earlierEmergency != null && guidance?.severity != 'emergency';

    final content = Column(
      key: const Key('diagnostic_questionnaire'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_assistanceOpen && _vehicle != null && _category != null)
          DriverAssistanceFlow(
            key: _assistanceFlowKey,
            vehicleId: _vehicle!.id,
            categoryCode: _category!.code,
            vehicleLabel:
                '${_vehicle!.registrationNumber} — ${_vehicle!.make} ${_vehicle!.model}',
            categoryLabel: _category!.name,
            locationService: context.read<DriverLocationService>(),
            assistanceService: context.read<AssistanceService>(),
            isSessionCurrent: () => _current,
            onReturnToReport: _closeAssistanceBeforeSend,
            onReturnHome: widget.onBackToHome,
            onOpenMyRequests: widget.onOpenMyRequests,
            onStartNewReport: _startAnotherAssistanceReport,
            knownIssueReportId: _assistanceSavedReportId,
            initialProblemDescription: _assistanceSavedReportId == null
                ? ''
                : _description.text.trim(),
            visible: widget.visible,
            tileLayerOverride: AssistanceMapTileLayerScope.maybeOf(context),
          )
        else ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              IconButton(
                key: const Key('diagnostic_back_button'),
                tooltip: 'Go back',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                visualDensity: VisualDensity.standard,
                onPressed: _busy ? null : _handleBack,
                icon: const BackButtonIcon(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    'Report a breakdown',
                    style: theme.textTheme.headlineMedium,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (!hasGuidance && !_confirmDiscardAnswers)
            _safetyPanel(safetyNotices),
          if (_busy) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(),
            Text(
              _eligibilityOperation != null
                  ? 'Checking whether you can request assistance…'
                  : 'Working…',
            ),
            if (_draft != null)
              const Text(
                'Wait for this submission attempt to finish before going back.',
              ),
          ],

          if (earlierEmergency != null && earlierEmergency != guidance)
            _guidanceCard(earlierEmergency),

          if (guidance != null) _guidanceCard(guidance),

          if (hasGuidance) ...[
            // General safety instructions were already shown
            // during the questionnaire. Do not repeat them
            // on the diagnostic result screen.

            // Preserve any additional server safety notices
            // that are not already displayed in the guidance.
            for (final notice in safetyNotices)
              if (notice != _basicNotice &&
                  notice != guidance?.outcome &&
                  notice != guidance?.action &&
                  notice != guidance?.warning &&
                  notice != earlierEmergency?.outcome &&
                  notice != earlierEmergency?.action &&
                  notice != earlierEmergency?.warning)
                _safetyPanel({notice}),
          ],
          if (_message != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Semantics(
                liveRegion: true,
                child: Text(_message!, key: const Key('diagnostic_message')),
              ),
            ),
          if (_assistanceBlock != null || _eligibilityRetry)
            _assistanceEligibilityNotice(),
          if (report == null && _confirmedReportId != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: const Text(
                'Your report was saved.',
                key: Key('diagnostic_confirmed_save'),
              ),
            ),
          if (report != null) ...[
            const SizedBox(height: 16),
            Card(
              key: const Key('diagnostic_saved_report'),
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Problem area', style: theme.textTheme.labelLarge),
                    const SizedBox(height: 4),
                    Text(
                      report.effectiveCategory ?? 'Not identified',
                      key: const Key('diagnostic_problem_area'),
                      style: theme.textTheme.titleLarge,
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Possible fault (preliminary)',
                      style: theme.textTheme.labelLarge,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      report.possibleFault ?? 'Not identified',
                      key: const Key('diagnostic_possible_fault'),
                      style: theme.textTheme.titleMedium,
                    ),
                  ],
                ),
              ),
            ),
            if (report.requiresAssistance &&
                report.vehicleContextMatches &&
                !unresolvedEmergency)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: FilledButton(
                  key: const Key('diagnostic_assistance_review'),
                  onPressed: (!_canAct || _busy) ? null : _openAssistance,
                  child: const Text('Continue to assistance'),
                ),
              ),
            const SizedBox(height: 4),
            TextButton(
              key: const Key('diagnostic_new_report'),
              style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: (!_canAct || _busy)
                  ? null
                  : () => unawaited(_loadVehicles()),
              child: const Text('Start another report'),
            ),
          ] else if (draft != null) ...[
            if (!_retryBlocked)
              _button(
                'Retry same submission',
                'diagnostic_retry_submission',
                () => unawaited(_sendDraft(draft)),
              ),
          ] else if (_confirmDiscardAnswers)
            _discardAnswersPrompt()
          else if (!_busy || _questionnaire != null)
            ..._selectionContent(),
        ],
      ],
    );
    return PopScope<Object?>(
      canPop: !widget.visible,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.visible) {
          _handleBack();
        }
      },
      child: content,
    );
  }

  @override
  void dispose() {
    _clearAssistanceEligibility();
    _clearSavedFeedback();
    _description.dispose();
    _answers.clear();
    _draft = null;
    super.dispose();
  }
}
