import 'package:flutter/material.dart';

import '../../services/assistance_service.dart';
import '../../services/driver_location_service.dart';
import 'assistance_details_screen.dart';
import 'assistance_submission_screen.dart';

/// Optional tile replacement for isolated widget tests. Never registered in
/// production: the real OpenStreetMap tile layer is used by default.
class AssistanceMapTileLayerScope extends InheritedWidget {
  const AssistanceMapTileLayerScope({
    required this.layer,
    required super.child,
    super.key,
  });

  final Widget layer;

  static Widget? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<AssistanceMapTileLayerScope>()
      ?.layer;

  @override
  bool updateShouldNotify(AssistanceMapTileLayerScope oldWidget) =>
      layer != oldWidget.layer;
}

/// Preserves the reviewed form while showing the final one-shot Send screen.
/// Owned by the driver's authenticated diagnostic screen (not a Navigator route).
class DriverAssistanceFlow extends StatefulWidget {
  const DriverAssistanceFlow({
    required this.vehicleId,
    required this.categoryCode,
    required this.vehicleLabel,
    required this.categoryLabel,
    required this.locationService,
    required this.assistanceService,
    required this.isSessionCurrent,
    required this.onReturnToReport,
    required this.onReturnHome,
    this.onOpenMyRequests,
    this.onStartNewReport,
    this.knownIssueReportId,
    this.initialProblemDescription = '',
    this.visible = true,
    this.tileLayerOverride,
    super.key,
  });

  final int vehicleId;
  final String categoryCode;
  final String vehicleLabel;
  final String categoryLabel;
  final DriverLocationService locationService;
  final AssistanceService assistanceService;
  final bool Function() isSessionCurrent;
  final VoidCallback onReturnToReport;
  final VoidCallback onReturnHome;
  final VoidCallback? onOpenMyRequests;
  final VoidCallback? onStartNewReport;
  final int? knownIssueReportId;
  final String initialProblemDescription;
  final bool visible;
  final Widget? tileLayerOverride;

  @override
  State<DriverAssistanceFlow> createState() => DriverAssistanceFlowState();
}

class DriverAssistanceFlowState extends State<DriverAssistanceFlow> {
  final _formKey = GlobalKey<AssistanceDetailsScreenState>();
  final _sendKey = GlobalKey<AssistanceSubmissionScreenState>();

  AssistanceDetailsDraft? _details;
  bool _onSendScreen = false;

  bool get _current => mounted && widget.isSessionCurrent();
  bool get _canAct => _current && widget.visible;

  /// Called by the outer diagnostic PopScope for Android system Back.
  /// The children also use the same handlers for their visible Back actions.
  void handleBack() {
    if (!_canAct) return;
    if (_onSendScreen) {
      _sendKey.currentState?.handleBack();
    } else {
      _formKey.currentState?.handleBack();
    }
  }

  void _confirmed(AssistanceDetailsDraft details) {
    if (!_canAct || _onSendScreen) return;
    setState(() {
      _details = details;
      _onSendScreen = true;
    });
  }

  void _editBeforeSending() {
    if (!_canAct || !_onSendScreen) return;
    // This callback is available ONLY before the coordinator's first POST.
    // Discarding an unsent coordinator is safe; the form stays mounted.
    setState(() {
      _onSendScreen = false;
      _details = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) return const SizedBox.shrink();
    return Column(
      key: const Key('driver_assistance_flow'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Offstage(
          offstage: _onSendScreen,
          child: ExcludeFocus(
            excluding: _onSendScreen,
            child: TickerMode(
              enabled: !_onSendScreen,
              child: AssistanceDetailsScreen(
                key: _formKey,
                vehicleId: widget.vehicleId,
                categoryCode: widget.categoryCode,
                vehicleLabel: widget.vehicleLabel,
                categoryLabel: widget.categoryLabel,
                locationService: widget.locationService,
                isSessionCurrent: widget.isSessionCurrent,
                onBackToChoice: widget.onReturnToReport,
                onDetailsConfirmed: _confirmed,
                requireProblemDescription: widget.knownIssueReportId == null,
                initialProblemDescription: widget.initialProblemDescription,
                visible: widget.visible && !_onSendScreen,
                tileLayerOverride: widget.tileLayerOverride,
              ),
            ),
          ),
        ),
        if (_details != null)
          Offstage(
            offstage: !_onSendScreen,
            child: ExcludeFocus(
              excluding: !_onSendScreen,
              child: TickerMode(
                enabled: _onSendScreen,
                child: AssistanceSubmissionScreen(
                  key: _sendKey,
                  details: _details!,
                  service: widget.assistanceService,
                  isSessionCurrent: widget.isSessionCurrent,
                  knownIssueReportId: widget.knownIssueReportId,
                  visible: widget.visible && _onSendScreen,
                  onCancelBeforeSending: _editBeforeSending,
                  // After a POST was attempted, NEVER dispose the coordinator
                  // just because the driver navigated Home. The parent keeps
                  // the entire diagnostic destination mounted offstage.
                  onLeave: widget.onReturnHome,
                  onOpenMyRequests: widget.onOpenMyRequests,
                  onStartNewReport: widget.onStartNewReport,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
