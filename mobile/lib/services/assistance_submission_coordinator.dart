import 'assistance_service.dart';

/// The form values are frozen before any network operation begins.
/// [knownIssueReportId] is non-null only for an already saved and verified
/// structured diagnostic report. Null means the driver skipped diagnostics.
class AssistanceSubmissionPlan {
  AssistanceSubmissionPlan({
    required this.vehicleId,
    required this.categoryCode,
    required this.problemDescription,
    required this.latitude,
    required this.longitude,
    required this.assistanceType,
    required this.breakdownAddress,
    required this.driverNotes,
    this.breakdownPlaceLabel,
    this.knownIssueReportId,
    this.urgencyLevel = 'medium',
  }) {
    if (vehicleId <= 0 ||
        categoryCode.trim().isEmpty ||
        categoryCode.length > 64 ||
        breakdownAddress.trim().isEmpty) {
      throw ArgumentError(
        'A vehicle, problem and breakdown location are required.',
      );
    }
    // Validate the entire assistance payload before the skip-report POST.
    // The placeholder ID is never submitted to Django.
    _buildRequest(knownIssueReportId ?? 1);
    if (knownIssueReportId == null) {
      _skipDraft = SkippedReportDraft(
        vehicleId: vehicleId,
        categoryCode: categoryCode,
        description: problemDescription,
      );
    }
  }

  final int vehicleId;
  final String categoryCode;
  final String problemDescription;
  final double latitude;
  final double longitude;
  final String assistanceType;
  final String breakdownAddress;
  final String? breakdownPlaceLabel;
  final String driverNotes;
  final int? knownIssueReportId;
  final String urgencyLevel;

  SkippedReportDraft? _skipDraft;

  bool get skipsTroubleshooting => knownIssueReportId == null;

  AssistanceRequestAttempt _buildRequest(int reportId) =>
      AssistanceRequestAttempt(
        issueReportId: reportId,
        vehicleId: vehicleId,
        latitude: latitude,
        longitude: longitude,
        assistanceType: assistanceType,
        breakdownAddress: breakdownAddress,
        breakdownPlaceLabel: breakdownPlaceLabel,
        driverNotes: driverNotes,
        urgencyLevel: urgencyLevel,
      );
}

enum AssistanceSubmissionStage {
  ready,
  checkingSession,
  sessionCheckRequired,
  savingSkippedReport,
  skippedReportRecoveryRequired,
  skippedReportRejected,
  skippedReportUncertain,
  sendingRequest,
  created,
  requestRejected,
  requestUncertain,
  sessionChanged,
}

typedef AssistanceSubmissionOutcome = ({
  AssistanceSubmissionStage stage,
  int? issueReportId,
  DriverAssistanceRequest? request,
  int? matchCount,
});

/// Session-owned, one-shot coordinator for BOTH assistance paths.
/// The parent widget must retain this instance while a submission is
/// uncertain and discard it when the originating account scope ends.
class AssistanceSubmissionCoordinator {
  AssistanceSubmissionCoordinator({
    required AssistanceService service,
    required AssistanceSubmissionPlan plan,
    required bool Function() isSessionCurrent,
  }) : this._(service, plan, isSessionCurrent, plan.knownIssueReportId);

  AssistanceSubmissionCoordinator._(
    this._service,
    this._plan,
    this._isSessionCurrent,
    this._reportId,
  );

  final AssistanceService _service;
  final AssistanceSubmissionPlan _plan;
  final bool Function() _isSessionCurrent;

  bool _started = false;
  bool _busy = false;
  int? _reportId;
  AssistanceRequestAttempt? _requestAttempt;
  DriverAssistanceRequest? _createdRequest;
  int? _matchCount;
  AssistanceSubmissionStage _stage = AssistanceSubmissionStage.ready;

  AssistanceSubmissionStage get stage => _stage;
  bool get busy => _busy;
  int? get reportId => _reportId;

  AssistanceSubmissionOutcome get outcome => (
    stage: _stage,
    issueReportId: _reportId,
    request: _createdRequest,
    matchCount: _matchCount,
  );

  void _requireAvailable() {
    if (_busy) {
      throw StateError('An assistance operation is still in progress.');
    }
  }

  AssistanceSubmissionOutcome _setStage(AssistanceSubmissionStage stage) {
    _stage = stage;
    return outcome;
  }

  AssistanceSubmissionOutcome _scopeChanged() {
    // Never make another request or expose previously returned data to a
    // different logged-in account. The originating parent must be disposed.
    _reportId = null;
    _requestAttempt = null;
    _createdRequest = null;
    _matchCount = null;
    return _setStage(AssistanceSubmissionStage.sessionChanged);
  }

  Future<AssistanceSubmissionOutcome> start() async {
    _requireAvailable();
    if (_started) {
      throw StateError('Submission already started. Do not resend it.');
    }
    _started = true; // Lock synchronously, before the first await.
    if (!_isSessionCurrent()) return _scopeChanged();
    _busy = true;
    try {
      if (_plan.skipsTroubleshooting) {
        return await _saveSkippedThenCreate();
      }
      return await _createOnce();
    } finally {
      _busy = false;
    }
  }

  /// The ONLY retry permitted for an uncertain skip save: reuse its UUID.
  /// The caller should label the button 'Recover saved report and continue'.
  Future<AssistanceSubmissionOutcome> recoverSkippedReport() async {
    _requireAvailable();
    if (!_plan.skipsTroubleshooting ||
        !{
          AssistanceSubmissionStage.skippedReportRecoveryRequired,
          AssistanceSubmissionStage.skippedReportUncertain,
        }.contains(_stage)) {
      throw StateError('Skipped report recovery is not available.');
    }
    if (!_isSessionCurrent()) return _scopeChanged();
    _busy = true;
    try {
      return await _saveSkippedThenCreate();
    } finally {
      _busy = false;
    }
  }

  Future<bool> _checkSessionBeforePost() async {
    if (!_isSessionCurrent()) {
      _scopeChanged();
      return false;
    }

    _setStage(AssistanceSubmissionStage.checkingSession);
    try {
      await _service.checkSubmissionSession();
    } catch (_) {
      if (!_isSessionCurrent()) {
        _scopeChanged();
      } else {
        _setStage(AssistanceSubmissionStage.sessionCheckRequired);
      }
      return false;
    }

    if (!_isSessionCurrent()) {
      _scopeChanged();
      return false;
    }
    return true;
  }

  /// Explicit continuation only while no assistance POST has been attempted.
  /// An old rejected skip may be rechecked, but never edited or given a new UUID.
  Future<AssistanceSubmissionOutcome> resumeAfterSessionCheck() async {
    _requireAvailable();

    final recoverableStage =
        _stage == AssistanceSubmissionStage.sessionCheckRequired ||
        (_stage == AssistanceSubmissionStage.skippedReportRejected &&
            _plan.skipsTroubleshooting);

    if (!_started || _requestAttempt != null || !recoverableStage) {
      throw StateError('This submission cannot be resumed.');
    }

    if (!_isSessionCurrent()) return _scopeChanged();

    _busy = true;
    try {
      if (_plan.skipsTroubleshooting) {
        return await _saveSkippedThenCreate();
      }
      return await _createOnce();
    } finally {
      _busy = false;
    }
  }

  Future<AssistanceSubmissionOutcome> _saveSkippedThenCreate() async {
    if (!_isSessionCurrent()) return _scopeChanged();
    if (_requestAttempt != null) {
      return _setStage(AssistanceSubmissionStage.requestUncertain);
    }
    if (!await _checkSessionBeforePost()) return outcome;

    _setStage(AssistanceSubmissionStage.savingSkippedReport);
    try {
      final reply = await _service.saveSkippedReport(_plan._skipDraft!);
      if (!_isSessionCurrent()) return _scopeChanged();
      switch (reply.state) {
        case SkipSaveState.saved:
          final id = reply.report?.id;
          if (id == null || id <= 0) {
            return _setStage(AssistanceSubmissionStage.skippedReportUncertain);
          }
          if (_reportId != null && _reportId != id) {
            return _setStage(AssistanceSubmissionStage.skippedReportUncertain);
          }
          _reportId = id;
          return await _createOnce();
        case SkipSaveState.confirmedNeedsRecovery:
          _reportId = reply.confirmedReportId;
          return _setStage(
            AssistanceSubmissionStage.skippedReportRecoveryRequired,
          );
        case SkipSaveState.authenticationRequired:
          return _setStage(AssistanceSubmissionStage.sessionCheckRequired);
        case SkipSaveState.rejected:
          return _setStage(AssistanceSubmissionStage.skippedReportRejected);
        case SkipSaveState.uncertain:
          return _setStage(AssistanceSubmissionStage.skippedReportUncertain);
      }
    } catch (_) {
      if (!_isSessionCurrent()) return _scopeChanged();
      return _setStage(AssistanceSubmissionStage.skippedReportUncertain);
    }
  }

  Future<AssistanceSubmissionOutcome> _createOnce() async {
    if (!_isSessionCurrent()) return _scopeChanged();
    final reportId = _reportId;
    if (reportId == null || reportId <= 0) {
      return _setStage(AssistanceSubmissionStage.skippedReportUncertain);
    }
    if (_requestAttempt != null) {
      // Never construct a fresh one-shot POST after any prior attempt.
      return _setStage(AssistanceSubmissionStage.requestUncertain);
    }
    if (!await _checkSessionBeforePost()) return outcome;

    final attempt = _plan._buildRequest(reportId);
    _requestAttempt = attempt; // Lock before first await.
    _setStage(AssistanceSubmissionStage.sendingRequest);
    try {
      final response = await _service.createAssistance(attempt);
      if (!_isSessionCurrent()) return _scopeChanged();
      switch (response.state) {
        case AssistanceSendState.created:
          _createdRequest = response.request;
          _matchCount = response.matchCount;
          return _setStage(AssistanceSubmissionStage.created);
        case AssistanceSendState.rejected:
          return _setStage(AssistanceSubmissionStage.requestRejected);
        case AssistanceSendState.uncertain:
          return _setStage(AssistanceSubmissionStage.requestUncertain);
      }
    } catch (_) {
      if (!_isSessionCurrent()) return _scopeChanged();
      // The server might have accepted the POST. GET reconciliation only.
      return _setStage(AssistanceSubmissionStage.requestUncertain);
    }
  }

  /// A read-only GET. An empty response does not authorize another POST.
  Future<AssistanceSubmissionOutcome> checkMyRequests() async {
    _requireAvailable();
    if (_stage != AssistanceSubmissionStage.requestUncertain ||
        _requestAttempt == null) {
      throw StateError('No uncertain assistance request to check.');
    }
    if (!_isSessionCurrent()) return _scopeChanged();
    _busy = true;
    try {
      final found = await _service.findCreatedAssistance(_requestAttempt!);
      if (!_isSessionCurrent()) return _scopeChanged();
      if (found != null) {
        _createdRequest = found;
        _matchCount = null; // GET does not establish the original match count.
        return _setStage(AssistanceSubmissionStage.created);
      }
      return _setStage(AssistanceSubmissionStage.requestUncertain);
    } catch (_) {
      if (!_isSessionCurrent()) return _scopeChanged();
      return _setStage(AssistanceSubmissionStage.requestUncertain);
    } finally {
      _busy = false;
    }
  }
}
