import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/assistance_service.dart';
import '../../services/assistance_submission_coordinator.dart';
import 'assistance_details_screen.dart';
import '../../widgets/breakdown_location_panel.dart';
import '../../widgets/request_essentials_card.dart';

/// Final, deliberate submission step after D4C.5 confirms a location and form.
/// No HTTP request occurs until the driver taps Send assistance request.
/// The owning driver shell must keep this widget mounted for uncertain outcomes.
class AssistanceSubmissionScreen extends StatefulWidget {
  const AssistanceSubmissionScreen({
    required this.details,
    required this.service,
    required this.isSessionCurrent,
    required this.onLeave,
    this.onOpenMyRequests,
    this.onStartNewReport,
    this.onCancelBeforeSending,
    this.knownIssueReportId,
    this.visible = true,
    super.key,
  });

  final AssistanceDetailsDraft details;
  final AssistanceService service;
  final bool Function() isSessionCurrent;
  final VoidCallback onLeave;
  final VoidCallback? onOpenMyRequests;
  final VoidCallback? onStartNewReport;

  /// Called only before the first request attempt, to edit the preserved form.
  final VoidCallback? onCancelBeforeSending;
  final int? knownIssueReportId;
  final bool visible;

  @override
  State<AssistanceSubmissionScreen> createState() =>
      AssistanceSubmissionScreenState();
}

class AssistanceSubmissionScreenState
    extends State<AssistanceSubmissionScreen> {
  late final AssistanceSubmissionCoordinator _coordinator;
  AssistanceSubmissionOutcome? _outcome;
  bool _busy = false;
  Object? _newReportOperation;
  String? _newReportMessage;

  bool get _sessionCurrent => mounted && widget.isSessionCurrent();
  bool get _canAct => _sessionCurrent && widget.visible && !_busy;

  AssistanceSubmissionStage get _stage =>
      _outcome?.stage ?? AssistanceSubmissionStage.ready;

  bool get _canLeave =>
      !_busy &&
      _stage != AssistanceSubmissionStage.checkingSession &&
      _stage != AssistanceSubmissionStage.savingSkippedReport &&
      _stage != AssistanceSubmissionStage.sendingRequest &&
      _stage != AssistanceSubmissionStage.skippedReportRecoveryRequired &&
      _stage != AssistanceSubmissionStage.skippedReportUncertain &&
      _stage != AssistanceSubmissionStage.requestUncertain;

  void _goToMyRequests() {
    if (!_canAct ||
        _stage != AssistanceSubmissionStage.created ||
        _outcome?.request == null) {
      return;
    }

    widget.onOpenMyRequests?.call();
  }

  /// Called by both the on-screen control and the parent's Android Back.
  /// A started/uncertain coordinator must never be reset to a fresh Send.
  void handleBack() {
    if (!_canAct || !_canLeave) return;
    if (_stage == AssistanceSubmissionStage.ready) {
      (widget.onCancelBeforeSending ?? widget.onLeave).call();
    } else {
      widget.onLeave();
    }
  }

  @override
  void initState() {
    super.initState();
    final details = widget.details;
    final plan = AssistanceSubmissionPlan(
      vehicleId: details.vehicleId,
      categoryCode: details.categoryCode,
      problemDescription: details.problemDescription,
      latitude: details.location.latitude,
      longitude: details.location.longitude,
      assistanceType: details.assistanceType,
      breakdownAddress: details.breakdownAddress,
      breakdownPlaceLabel: details.location.selectedPlaceLabel,
      driverNotes: details.driverNotes,
      knownIssueReportId: widget.knownIssueReportId,
    );
    _coordinator = AssistanceSubmissionCoordinator(
      service: widget.service,
      plan: plan,
      isSessionCurrent: widget.isSessionCurrent,
    );
  }

  @override
  void didUpdateWidget(covariant AssistanceSubmissionScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // An offstage account/route cannot complete an old eligibility check.
    // Never reset an in-flight or uncertain submission coordinator here.
    if (!widget.visible && _newReportOperation != null) {
      _newReportOperation = null;
      _newReportMessage = null;
      _busy = false;
    }

    // The Driver starts another report through Home -> Report a breakdown.
    // Only a CONFIRMED old request may be reset, and only after a fresh
    // backend eligibility GET. Uncertain submissions remain protected.
    if (widget.visible &&
        !oldWidget.visible &&
        _stage == AssistanceSubmissionStage.created &&
        _outcome?.request != null &&
        widget.onStartNewReport != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_canAct && _stage == AssistanceSubmissionStage.created) {
          unawaited(_startAnotherReport());
        }
      });
    }
  }

  Future<void> _startAnotherReport() async {
    final request = _outcome?.request;
    if (!_canAct ||
        _stage != AssistanceSubmissionStage.created ||
        request == null ||
        widget.onStartNewReport == null) {
      return;
    }

    final operation = Object();
    bool ownsOperation() =>
        identical(_newReportOperation, operation) &&
        _sessionCurrent &&
        widget.visible &&
        _stage == AssistanceSubmissionStage.created &&
        _outcome?.request?.id == request.id;

    setState(() {
      _newReportOperation = operation;
      _newReportMessage = null;
      _busy = true;
    });

    var startNew = false;
    try {
      final eligibility = await widget.service.checkEligibility();
      if (!ownsOperation()) return;
      if (eligibility == AssistanceEligibility.eligible) {
        startNew = true;
      } else {
        setState(() {
          _newReportMessage = switch (eligibility) {
            AssistanceEligibility.activeRequest =>
              'You already have an active assistance request. '
                  'Open My Requests to review it.',
            AssistanceEligibility.paymentRequired =>
              'A completed service still requires payment. '
                  'Open My Requests to review it.',
            AssistanceEligibility.eligible => null,
          };
        });
      }
    } catch (_) {
      if (ownsOperation()) {
        setState(() {
          _newReportMessage =
              'Could not check whether another request is allowed. '
              'Check the connection and try again.';
        });
      }
    } finally {
      if (mounted && identical(_newReportOperation, operation)) {
        setState(() {
          _newReportOperation = null;
          _busy = false;
        });
      }
    }

    if (startNew &&
        _canAct &&
        _stage == AssistanceSubmissionStage.created &&
        _outcome?.request?.id == request.id) {
      widget.onStartNewReport?.call();
    }
  }

  Future<void> _start() async {
    if (!_canAct || _outcome != null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _coordinator.start();
      if (_sessionCurrent) {
        setState(() => _outcome = result);
        _showCreatedStatus();
      }
    } catch (_) {
      // The attempt could have been accepted. Never enable another POST.
      if (_sessionCurrent) {
        setState(() => _outcome = _coordinator.outcome);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _recoverSkip() async {
    if (!_canAct) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result =
          _stage == AssistanceSubmissionStage.sessionCheckRequired ||
              _stage == AssistanceSubmissionStage.skippedReportRejected
          ? await _coordinator.resumeAfterSessionCheck()
          : await _coordinator.recoverSkippedReport();
      if (_sessionCurrent) {
        setState(() => _outcome = result);
        _showCreatedStatus();
      }
    } catch (_) {
      if (_sessionCurrent) {
        setState(() => _outcome = _coordinator.outcome);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _checkRequests() async {
    if (!_canAct) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _coordinator.checkMyRequests();
      if (_sessionCurrent) {
        setState(() => _outcome = result);
        _showCreatedStatus();
      }
    } catch (_) {
      if (_sessionCurrent) {
        setState(() => _outcome = _coordinator.outcome);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  void _showCreatedStatus() {
    if (_stage != AssistanceSubmissionStage.created) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_sessionCurrent ||
          !widget.visible ||
          _stage != AssistanceSubmissionStage.created) {
        return;
      }

      // Show the confirmation without scrolling another tab or account.
      // No animation, API request or navigation operation is started.
      unawaited(Scrollable.ensureVisible(context, alignment: 0));
    });
  }

  Widget _createdContent() {
    final theme = Theme.of(context);

    return Card(
      key: const Key('assistance_created_summary'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.check_circle_outline,
                size: 48,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Text(
                'Request sent!',
                key: const Key('assistance_request_created'),
                textAlign: TextAlign.center,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Request sent. Track garage responses and updates in My Requests.',
              key: Key('assistance_provider_status_message'),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusContent(AssistanceSubmissionStage stage) {
    final result = _outcome;
    switch (stage) {
      case AssistanceSubmissionStage.ready:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Check the vehicle, breakdown pin and assistance type '
              'before sending.',
              key: Key('assistance_send_warning'),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const Key('assistance_send_request'),
              onPressed: _canAct ? () => unawaited(_start()) : null,
              icon: const Icon(Icons.send_outlined),
              label: const Text('Send request'),
            ),
          ],
        );
      case AssistanceSubmissionStage.checkingSession:
        return const Text('Checking sign-in before continuing…');
      case AssistanceSubmissionStage.sessionCheckRequired:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Your sign-in could not be verified, or expired before this '
              'attempt completed. No assistance request has been sent by '
              'this workflow. Check your connection and continue.',
              key: Key('assistance_session_check_notice'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('assistance_recover_skip'),
              onPressed: _canAct ? () => unawaited(_recoverSkip()) : null,
              icon: const Icon(Icons.sync),
              label: const Text('Check sign-in and continue'),
            ),
          ],
        );
      case AssistanceSubmissionStage.savingSkippedReport:
      case AssistanceSubmissionStage.sendingRequest:
        return const Text('Request in progress. Do not send it again.');
      case AssistanceSubmissionStage.skippedReportRecoveryRequired:
      case AssistanceSubmissionStage.skippedReportUncertain:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'The skipped-report save needs confirmation. Recovery will '
              'reuse the same submission ID, not make a new report.',
              key: Key('assistance_skip_recovery_notice'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('assistance_recover_skip'),
              onPressed: _canAct ? () => unawaited(_recoverSkip()) : null,
              icon: const Icon(Icons.sync),
              label: const Text('Recover saved report and continue'),
            ),
          ],
        );
      case AssistanceSubmissionStage.skippedReportRejected:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'The last skip submission was not accepted. An earlier attempt '
              'may already have saved the report. Recheck the same submission '
              'after verifying sign-in; its submission ID will not change.',
              key: Key('assistance_skip_rejected'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('assistance_recover_skip'),
              onPressed: _canAct ? () => unawaited(_recoverSkip()) : null,
              icon: const Icon(Icons.sync),
              label: const Text('Recheck same report and continue'),
            ),
          ],
        );
      case AssistanceSubmissionStage.requestRejected:
        return const Text(
          'The assistance request was rejected. You may already have an '
          'active request or a completed job awaiting payment. Check My Requests '
          'before starting another report.',
          key: Key('assistance_request_rejected'),
        );
      case AssistanceSubmissionStage.requestUncertain:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'We cannot confirm whether the request was saved. Do not send '
              'another request. Checking My Requests will not create one.',
              key: Key('assistance_request_uncertain'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('assistance_check_requests'),
              onPressed: _canAct ? () => unawaited(_checkRequests()) : null,
              icon: const Icon(Icons.search),
              label: const Text('Check My Requests'),
            ),
          ],
        );
      case AssistanceSubmissionStage.created:
        final request = result?.request;
        if (request == null) {
          return const Text(
            'The request confirmation could not be displayed. '
            'Check My Requests before sending another request.',
            key: Key('assistance_confirmation_unavailable'),
          );
        }
        return _createdContent();
      case AssistanceSubmissionStage.sessionChanged:
        return const SizedBox.shrink();
    }
  }

  Widget _summaryField(String label, String value, {Key? key}) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: '$label: ',
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        TextSpan(text: value),
      ],
    ),
    key: key,
  );

  @override
  Widget build(BuildContext context) {
    if (!widget.isSessionCurrent()) {
      return const SizedBox.shrink();
    }
    final details = widget.details;
    final stage = _outcome?.stage ?? AssistanceSubmissionStage.ready;
    final canLeave = _canLeave;

    if (stage == AssistanceSubmissionStage.created &&
        _outcome?.request != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(
          key: const Key('assistance_submission_screen'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _statusContent(stage),
            const SizedBox(height: 20),
            if (widget.onOpenMyRequests != null) ...[
              FilledButton.icon(
                key: const Key('assistance_go_to_my_requests'),
                style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: _canAct ? _goToMyRequests : null,
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('Go to My Requests'),
              ),
              const SizedBox(height: 8),
            ],
            if (_newReportMessage != null) ...[
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  _newReportMessage!,
                  key: const Key('assistance_new_report_message'),
                ),
              ),
            ],
            if (canLeave)
              TextButton(
                key: const Key('assistance_leave_submission'),
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: _canAct ? handleBack : null,
                child: const Text('Return to Home'),
              ),
          ],
        ),
      );
    }

    return Column(
      key: const Key('assistance_submission_screen'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          stage == AssistanceSubmissionStage.created
              ? 'Assistance request'
              : 'Send roadside assistance request',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        const SizedBox(height: 12),
        RequestEssentialsCard(
          items: [
            RequestEssentialItem(
              label: 'Problem',
              value: details.problemDescription.isEmpty
                  ? 'See saved diagnostic report'
                  : details.problemDescription,
              icon: Icons.report_problem_outlined,
            ),
            RequestEssentialItem(
              label: 'Type',
              value: details.assistanceType == 'assessment'
                  ? 'Roadside assistance / assessment'
                  : 'Recovery / towing',
              icon: Icons.build_outlined,
            ),
            RequestEssentialItem(
              label: 'Landmark',
              value: details.breakdownAddress,
              icon: Icons.place_outlined,
              key: const Key('assistance_submission_landmark'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        BreakdownLocationPanel(
          location: details.location.displayLabel,
          locationKey: const Key('assistance_submission_location'),
        ),
        if (details.driverNotes.isNotEmpty) ...[
          const SizedBox(height: 8),
          _summaryField('Notes', details.driverNotes),
        ],
        const SizedBox(height: 16),
        if (_busy) const LinearProgressIndicator(),
        _statusContent(stage),
        const SizedBox(height: 16),
        if (canLeave)
          TextButton(
            key: const Key('assistance_leave_submission'),
            onPressed: _canAct ? handleBack : null,
            child: Text(
              stage == AssistanceSubmissionStage.ready
                  ? 'Edit request details'
                  : 'Return to Home',
            ),
          ),
      ],
    );
  }
}
