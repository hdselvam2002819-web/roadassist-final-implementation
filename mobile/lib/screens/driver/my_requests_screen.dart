import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/driver_requests_service.dart';

/// Driver-only, account-scoped request history. Not mounted for other roles.
/// The parent captures the authenticated account scope in isSessionCurrent.
class MyRequestsScreen extends StatefulWidget {
  const MyRequestsScreen({
    required this.service,
    required this.isSessionCurrent,
    required this.onReportBreakdown,
    required this.onBackToHome,
    required this.onActionBusyChanged,
    super.key,
  });

  final DriverRequestsService service;
  final bool Function() isSessionCurrent;
  final VoidCallback onReportBreakdown;
  final VoidCallback onBackToHome;
  final ValueChanged<bool> onActionBusyChanged;

  @override
  State<MyRequestsScreen> createState() => _MyRequestsScreenState();
}

class _MyRequestsScreenState extends State<MyRequestsScreen> {
  List<DriverRequestInfo> _requests = const [];
  DriverRequestInfo? _detail;
  int? _selectedId;
  bool _loadingList = false;
  bool _loadingDetail = false;
  bool _performingAction = false;
  bool _hasLoaded = false;
  String? _listError;
  String? _detailError;
  String? _feedback;
  int? _feedbackRequestId;

  // Completion uses the existing in-page confirmation.
  // Cancellation is armed only after its dialog is confirmed.
  String? _confirmation;

  int? _cancelRequestId;
  DialogRoute<bool>? _cancelDialog;

  final Set<String> _attemptedActions = {};

  bool get _current => mounted && widget.isSessionCurrent();

  bool get _cardInteractionBusy =>
      _performingAction ||
      _loadingList ||
      _loadingDetail ||
      _cancelRequestId != null;

  bool _ownsAction(DriverRequestInfo request, String action) {
    if (!_current) {
      return false;
    }
    return switch (action) {
      'cancel' => _cancelRequestId == request.id,
      'complete' => _selectedId == request.id,
      _ => false,
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current) {
        unawaited(_loadRequests());
      }
    });
  }

  Future<void> _loadRequests() async {
    if (!_current || _loadingList) {
      return;
    }
    setState(() {
      _loadingList = true;
      _listError = null;
    });
    try {
      final result = await widget.service.listRequests();
      if (!_current) {
        return;
      }
      setState(() {
        _requests = result;
        _hasLoaded = true;
      });
    } catch (_) {
      if (!_current) {
        return;
      }
      setState(() {
        _listError = 'Could not refresh your requests. Check the connection and try again.';
      });
    } finally {
      if (_current) {
        setState(() => _loadingList = false);
      }
    }
  }

  Future<void> _openDetail(int id) async {
    if (!_current || _cardInteractionBusy) {
      return;
    }
    if (_selectedId == id) {
      setState(() {
        _selectedId = null;
        _detail = null;
        _confirmation = null;
        _detailError = null;
      });
      return;
    }
    setState(() {
      _selectedId = id;
      _detail = null;
      _confirmation = null;
      _detailError = null;
    });
    await _refreshDetail();
  }

  void _handleSystemBack(bool didPop) {
    if (didPop || !_current || _performingAction || _cancelRequestId != null) {
      return;
    }
    if (_confirmation != null) {
      setState(() => _confirmation = null);
    } else if (_selectedId != null) {
      setState(() {
        _selectedId = null;
        _detail = null;
        _confirmation = null;
        _detailError = null;
      });
    } else {
      widget.onBackToHome();
    }
  }

  void _replaceRequest(DriverRequestInfo updated) {
    _requests = List<DriverRequestInfo>.unmodifiable([
      for (final request in _requests)
        if (request.id == updated.id) updated else request,
    ]);

    if (_selectedId == updated.id) {
      _detail = updated;
    }
  }

  Future<void> _refreshDetail() async {
    final id = _selectedId;
    if (!_current || id == null || _cardInteractionBusy) {
      return;
    }
    setState(() {
      _loadingDetail = true;
      _detailError = null;
      _confirmation = null;
    });
    try {
      final updated = await widget.service.requestDetail(id);
      if (!_current || _selectedId != id) {
        return;
      }
      setState(() => _replaceRequest(updated));
    } catch (_) {
    } finally {
      if (_current) {
        setState(() => _loadingDetail = false);
      }
    }
  }

  Future<void> _refreshAll() async {
    if (!_current || _cardInteractionBusy) {
      return;
    }
    await _loadRequests();
    if (_current) {
      await _refreshDetail();
    }
  }

  void _ask(DriverRequestInfo request, String action) {
    if (!_current ||
        action != 'complete' ||
        _cardInteractionBusy ||
        _detailError != null ||
        _selectedId != request.id ||
        _attemptedActions.contains('${request.id}:complete') ||
        !request.canConfirmCompletion) {
      return;
    }
    setState(() => _confirmation = 'complete');
  }

  Future<void> _cancelFromCard(DriverRequestInfo request) async {
    if (!_current ||
        _cardInteractionBusy ||
        _confirmation != null ||
        !request.canCancel ||
        _attemptedActions.contains('${request.id}:cancel')) {
      return;
    }

    final navigator = Navigator.of(context);
    setState(() => _cancelRequestId = request.id);

    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        key: const Key('driver_request_cancel_dialog'),
        scrollable: true,
        title: const Text('Cancel this request?'),
        content: const Text(
          'Only a request that has not been accepted can be cancelled. '
          'The server will check its latest status.',
        ),
        actions: [
          TextButton(
            key: const Key('driver_request_keep_button'),
            style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep request'),
          ),
          FilledButton(
            key: const Key('driver_request_confirm_action'),
            style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () =>
                Navigator.of(dialogContext)
                    .pop(_current && _cancelRequestId == request.id),
            child: const Text('Yes, cancel request'),
          ),
        ],
      ),
    );

    _cancelDialog = route;

    try {
      final confirmed = await navigator.push<bool>(route);
      if (!_ownsAction(request, 'cancel') || confirmed != true) {
        return;
      }

      setState(() => _confirmation = 'cancel');
      await _perform(request, 'cancel');
    } finally {
      if (identical(_cancelDialog, route)) {
        _cancelDialog = null;
      }
      if (_current && _cancelRequestId == request.id) {
        setState(() => _cancelRequestId = null);
      }
    }
  }

  /// One explicit attempt per request/action in this screen's lifetime.
  /// An uncertain POST is reconciled using GET, never repeated automatically.
  Future<void> _perform(DriverRequestInfo request, String action) async {
    final key = '${request.id}:$action';

    if (!_ownsAction(request, action) ||
        _confirmation != action ||
        _performingAction ||
        _loadingList ||
        _loadingDetail ||
        _attemptedActions.contains(key)) {
      return;
    }

    if ((action == 'cancel' && !request.canCancel) ||
        (action == 'complete' && !request.canConfirmCompletion)) {
      return;
    }

    _attemptedActions.add(key);
    setState(() {
      _performingAction = true;
      _confirmation = null;
      _feedback = null;
      _feedbackRequestId = request.id;
    });

    widget.onActionBusyChanged(true);
    final expectedStatus = action == 'cancel' ? 'cancelled' : 'completed';

    try {
      // The parent callback must not allow a now-obsolete action to dispatch.
      if (!_ownsAction(request, action)) {
        return;
      }

      final updated = action == 'cancel'
          ? await widget.service.cancel(request.id)
          : await widget.service.confirmCompletion(request.id);

      // Guard 1: successful POST publication.
      if (!_ownsAction(request, action)) {
        return;
      }

      setState(() {
        _replaceRequest(updated);
        _feedback = action == 'cancel'
            ? 'The server confirmed this request was cancelled.'
            : 'The server confirmed completion. Payment will be handled '
                  'in a later phase.';
      });
    } catch (_) {
      // Guard 2: permission to start reconciliation.
      if (!_ownsAction(request, action)) {
        return;
      }

      try {
        final latest = await widget.service.requestDetail(request.id);

        // Guard 3: reconciliation publication.
        if (!_ownsAction(request, action)) {
          return;
        }

        setState(() {
          _replaceRequest(latest);

          if (latest.status == expectedStatus) {
            _feedback =
                'The latest server status confirms this action succeeded.';
          } else if (action == 'cancel' && !latest.canCancel) {
            _feedback =
                'This request can no longer be cancelled because its server '
                'status has changed. Review the updated status.';
          } else {
            _feedback =
                'The action could not be confirmed. Do not send it again. '
                'Refresh requests to check the latest server status.';
          }
        });
      } catch (_) {
        // Guard 4: reconciliation-failure publication.
        if (!_ownsAction(request, action)) {
          return;
        }

        setState(() {
          _feedback =
              'The action outcome is uncertain. Do not send it again. '
              'Refresh requests to check with the server.';
        });
      }
    } finally {
      try {
        // Read-only refresh, including after an HTTP 400 or uncertain result.
        // _loadRequests preserves feedback and the one-shot action lock.
        if (action == 'cancel' && _ownsAction(request, action)) {
          await _loadRequests();
        }
      } finally {
        if (_current) {
          setState(() => _performingAction = false);
          widget.onActionBusyChanged(false);
        }
      }
    }
  }

  String _date(DateTime? value, {bool friendly = false}) {
    if (value == null) {
      return 'Time not available';
    }

    String two(int number) => number.toString().padLeft(2, '0');

    if (friendly) {
      const months = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ];
      final hour = value.hour % 12;
      final displayHour = hour == 0 ? 12 : hour;
      final period = value.hour < 12 ? 'AM' : 'PM';

      return '${value.day} ${months[value.month - 1]} ${value.year} · '
          '$displayHour:${two(value.minute)} $period';
    }

    return '${value.year}-${two(value.month)}-${two(value.day)} '
        '${two(value.hour)}:${two(value.minute)}';
  }

  Widget _line(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 2),
        Text(value.isEmpty ? 'Not provided' : value),
      ],
    ),
  );

  Widget _status(DriverRequestInfo request) => Chip(
    key: Key('driver_request_status_${request.id}'),
    label: Text(request.statusLabel),
    visualDensity: VisualDensity.compact,
  );

  Widget _requestActions(DriverRequestInfo request) {
    final attempted = _attemptedActions.contains('${request.id}:cancel');

    final viewButton = OutlinedButton.icon(
      key: Key('driver_request_open_${request.id}'),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      ),
      onPressed: _cardInteractionBusy ? null : () => _openDetail(request.id),
      icon: Icon(
        _selectedId == request.id ? Icons.expand_less : Icons.info_outline,
        size: 18,
      ),
      label: Text(_selectedId == request.id ? 'Hide details' : 'View details'),
    );

    if (!request.canCancel) {
      return viewButton;
    }

    final cancelButton = OutlinedButton.icon(
      key: Key('driver_request_cancel_${request.id}'),
      style: OutlinedButton.styleFrom(
        foregroundColor: Theme.of(context).colorScheme.error,
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      ),
      onPressed: _cardInteractionBusy || _confirmation != null || attempted
          ? null
          : () => _cancelFromCard(request),
      icon: const Icon(Icons.cancel_outlined, size: 18),
      label: const Text('Cancel request'),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final useRow =
                constraints.maxWidth >= 320 &&
                MediaQuery.textScalerOf(context).scale(14) <= 18;

            if (!useRow) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [viewButton, const SizedBox(height: 8), cancelButton],
              );
            }

            return Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Flexible(fit: FlexFit.loose, child: viewButton),
                const SizedBox(width: 18),
                Flexible(fit: FlexFit.loose, child: cancelButton),
              ],
            );
          },
        ),
        if (attempted && !_performingAction) ...[
          const SizedBox(height: 8),
          Text(
            'Cancellation has already been attempted. Refresh requests to '
            'check its outcome; it will not be sent again from this screen.',
            key: Key('driver_request_cancel_locked_${request.id}'),
          ),
        ],
      ],
    );
  }

  Widget _requestCard(DriverRequestInfo request) {
    final theme = Theme.of(context);
    final secondaryColor = theme.colorScheme.onSurfaceVariant;
    final vehicleLabel = request.vehicleLabel.trim();

    return Card(
      key: Key('driver_request_card_${request.id}'),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final heading = Text(
                  request.assistanceType == null
                      ? 'Assistance type not recorded'
                      : request.assistanceLabel,
                  key: Key('driver_request_heading_${request.id}'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                );

                final useRow =
                    constraints.maxWidth >= 320 &&
                    MediaQuery.textScalerOf(context).scale(14) <= 18;

                if (!useRow) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      heading,
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerRight,
                        child: _status(request),
                      ),
                    ],
                  );
                }

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 3, child: heading),
                    const SizedBox(width: 12),
                    Flexible(
                      flex: 2,
                      child: Align(
                        alignment: Alignment.topRight,
                        child: _status(request),
                      ),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.directions_car_outlined,
                  size: 18,
                  color: secondaryColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    vehicleLabel.isEmpty
                        ? 'Vehicle details not recorded'
                        : vehicleLabel,
                    key: Key('driver_request_vehicle_${request.id}'),
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.calendar_today_outlined,
                  size: 18,
                  color: secondaryColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _date(request.requestedAt, friendly: true),
                    key: Key('driver_request_date_${request.id}'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: secondaryColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _requestActions(request),
            if (_feedbackRequestId == request.id && _feedback != null) ...[
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  _feedback!,
                  key: const Key('driver_request_action_feedback'),
                ),
              ),
            ],
            if (_performingAction && _cancelRequestId == request.id)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Center(child: CircularProgressIndicator()),
              ),
            if (_selectedId == request.id) _detailPanel(request.id),
          ],
        ),
      ),
    );
  }

  Widget _detailPanel(int requestId) {
    final detail = _detail;
    return Column(
      key: const Key('driver_request_detail_panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 24),
        if (_loadingDetail) const Center(child: CircularProgressIndicator()),
        if (_detailError != null) ...[
          Text(_detailError!, key: const Key('driver_request_detail_error')),
          const SizedBox(height: 8),
        ],
        OutlinedButton.icon(
          key: const Key('driver_request_refresh_detail'),
          onPressed: _cardInteractionBusy ? null : _refreshDetail,
          icon: const Icon(Icons.refresh),
          label: const Text('Refresh status'),
        ),
        if (detail != null && detail.id == requestId) ...[
          const SizedBox(height: 12),
          _line('Issue', '${detail.categoryName}\n${detail.issueDescription}'),
          _line('Assistance', detail.assistanceLabel),
          _line('Urgency', detail.urgency),
          _line('Breakdown location', detail.breakdownLocationLabel),
          _line('Additional landmark (driver-entered)', detail.address),
          _line('Additional driver notes', detail.driverNotes),
          _line('Current status', detail.statusLabel),
          if (detail.provider == null)
            const Text(
              'No provider has accepted this request yet.',
              key: Key('driver_request_no_provider'),
            )
          else ...[
            const SizedBox(height: 8),
            Text(
              'Accepted provider',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            _line('Name', detail.provider!.name),
            _line(
              'Type / area',
              '${detail.provider!.type} · ${detail.provider!.area}',
            ),
            _line('Contact number', detail.provider!.phone),
          ],
          if (detail.isCompletedAwaitingPayment) ...[
            const SizedBox(height: 8),
            const Text(
              'Service completion is recorded. Payment integration is not '
              'available yet; a completed unpaid request may block a new one.',
              key: Key('driver_request_payment_pending'),
            ),
          ],
          const SizedBox(height: 12),
          Text(
            'Status history',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          if (detail.history.isEmpty)
            const Text('No status changes have been recorded yet.')
          else
            for (final entry in detail.history)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${entry.label} · ${_date(entry.timestamp)}',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    if (entry.note.isNotEmpty) Text(entry.note),
                  ],
                ),
              ),
          if (!_cardInteractionBusy &&
              _detailError == null &&
              _selectedId == detail.id &&
              _confirmation == null &&
              detail.canConfirmCompletion &&
              !_attemptedActions.contains('${detail.id}:complete'))
            FilledButton.icon(
              key: const Key('driver_request_complete_button'),
              onPressed: () => _ask(detail, 'complete'),
              icon: const Icon(Icons.check_circle_outline),
              label: const Text('Confirm provider finished the work'),
            ),
          if (_confirmation == 'complete') ...[
            const SizedBox(height: 8),
            Text(
              'Has the provider finished the work? Confirm only after the work is complete.',
              key: const Key('driver_request_action_confirmation'),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  key: const Key('driver_request_keep_button'),
                  onPressed: () => setState(() => _confirmation = null),
                  child: const Text('Go back'),
                ),
                FilledButton(
                  key: const Key('driver_request_confirm_action'),
                  onPressed: _performingAction
                      ? null
                      : () => _perform(detail, 'complete'),
                  child: const Text('Yes, confirm completion'),
                ),
              ],
            ),
          ],
          if (_performingAction && _cancelRequestId == null)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ],
    );
  }

  @override
  void dispose() {
    final route = _cancelDialog;
    _cancelDialog = null;

    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final navigator = route.navigator;
        if (navigator != null && navigator.mounted && route.isActive) {
          navigator.removeRoute(route);
        }
      });
    }

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) {
      return const SizedBox.shrink();
    }
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) => _handleSystemBack(didPop),
      child: Column(
        key: const Key('driver_my_requests'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('My Requests', style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 8),
          const Text(
            'View your assistance requests and check their latest status.',
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const Key('driver_requests_refresh'),
            onPressed: _cardInteractionBusy ? null : _refreshAll,
            icon: const Icon(Icons.refresh),
            label: const Text('Refresh requests'),
          ),
          if (_loadingList)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_listError != null) ...[
            const SizedBox(height: 8),
            Text(_listError!, key: const Key('driver_requests_error')),
          ],
          if (_hasLoaded && _requests.isEmpty && !_loadingList) ...[
            const SizedBox(height: 16),
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('No assistance requests yet.'),
              ),
            ),
            FilledButton(
              key: const Key('driver_requests_report_breakdown'),
              onPressed: widget.onReportBreakdown,
              child: const Text('Report a breakdown'),
            ),
          ],
          if (_requests.isNotEmpty) ...[
            const SizedBox(height: 12),
            for (final request in _requests) _requestCard(request),
          ],
        ],
      ),
    );
  }
}
