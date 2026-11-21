import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/driver_requests_service.dart';
import '../../services/api_exception.dart';
import '../../services/phone_dialer.dart';
import '../../widgets/request_profile_photo.dart';
import '../../widgets/breakdown_location_panel.dart';
import '../../widgets/request_urgency_badge.dart';
import '../../widgets/request_progress_status_colors.dart';
import '../../widgets/request_vehicle_icon.dart';

/// Driver-only, account-scoped request history. Not mounted for other roles.
/// The parent captures the authenticated account scope in isSessionCurrent.
class MyRequestsScreen extends StatefulWidget {
  const MyRequestsScreen({
    required this.service,
    required this.isSessionCurrent,
    required this.onReportBreakdown,
    required this.onBackToHome,
    required this.onActionBusyChanged,
    this.openCheckout,
    this.returnRequestId,
    this.returnRequestRevision = 0,
    this.initialTab = 0,
    super.key,
  });

  final DriverRequestsService service;
  final bool Function() isSessionCurrent;
  final VoidCallback onReportBreakdown;
  final VoidCallback onBackToHome;
  final ValueChanged<bool> onActionBusyChanged;

  /// Injectable for widget tests; defaults to an external secure browser.
  final Future<bool> Function(Uri)? openCheckout;

  /// Untrusted navigation hint from the browser, always checked by the
  /// authenticated service-request API before displaying details.
  final int? returnRequestId;
  final int returnRequestRevision;

  /// Presentation-only destination used by the Driver Home quick tiles.
  /// 0=New, 1=Active, 2=Done. Browser returns still take priority.
  final int initialTab;

  @override
  State<MyRequestsScreen> createState() => _MyRequestsScreenState();
}

class _MyRequestsScreenState extends State<MyRequestsScreen>
    with WidgetsBindingObserver {
  List<DriverRequestInfo> _requests = const [];
  DriverRequestInfo? _detail;
  int? _selectedId;
  int _requestTab = 0; // 0=New, 1=Active, 2=Done.
  Timer? _liveRefreshTimer;
  bool _liveRefreshInFlight = false;
  bool _appInForeground = true;
  static const _refreshEvery = Duration(seconds: 15);

  bool _loadingList = false;
  bool _loadingDetail = false;
  bool _performingAction = false;
  bool _startingCheckout = false;
  bool _hasLoaded = false;
  String? _listError;
  String? _detailError;
  String? _feedback;
  // Presentation only: anchor a payment-browser notice to the affected job.
  // The backend remains the only authority for paid/unpaid status.
  int? _paymentNoticeRequestId;

  // Completion uses the existing in-page confirmation.
  // Cancellation is armed only after its dialog is confirmed.
  String? _confirmation;

  int? _cancelRequestId;
  int? _retryingRequestId;
  DialogRoute<bool>? _cancelDialog;

  final Set<String> _attemptedActions = {};

  bool get _current => mounted && widget.isSessionCurrent();

  // The Done tab shows completed jobs with payment pending first, followed
  // by verified paid jobs. No-charge, unavailable-payment and other terminal
  // requests remain visible. Django remains the payment authority.
  // New and Active retain the existing newest-first API presentation.
  int _donePriority(DriverRequestInfo request) {
    if (request.status == 'completed') {
      if (request.paymentStatus == 'pending') return 0;
      if (request.isPaid) return 1;
      if (request.isNoCharge) return 2;
      return 3; // Payment unavailable or not yet confirmed.
    }
    if (request.status == 'cancelled') return 4;
    return 5; // Other terminal states, such as rejected.
  }

  List<DriverRequestInfo> _visibleRequests() {
    final shown = _requests
        .where(
          (request) => driverRequestTabForStatus(request.status) == _requestTab,
        )
        .toList();
    if (_requestTab != 2) return shown;

    shown.sort((a, b) {
      final priority = _donePriority(a).compareTo(_donePriority(b));
      if (priority != 0) return priority;
      if (a.requestedAt != null && b.requestedAt != null) {
        final date = b.requestedAt!.compareTo(a.requestedAt!);
        if (date != 0) return date;
      }
      return b.id.compareTo(a.id);
    });
    return shown;
  }

  bool get _cardInteractionBusy =>
      _performingAction ||
      _startingCheckout ||
      _loadingList ||
      _loadingDetail ||
      _liveRefreshInFlight ||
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
    WidgetsBinding.instance.addObserver(this);
    _requestTab = widget.initialTab.clamp(0, 2).toInt();
    if (widget.returnRequestId != null) {
      _selectedId = widget.returnRequestId;
      _requestTab = 2; // Completed services live under Done.
    }
    _liveRefreshTimer = Timer.periodic(_refreshEvery, (_) {
      unawaited(_refreshQuietly());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current) return;
      ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
      unawaited(_loadInitialRequests());
    });
  }

  Future<void> _loadInitialRequests() async {
    await _loadRequests();
    final id = _selectedId;
    if (!_current || id == null || _loadingList) return;
    if (!_requests.any((item) => item.id == id)) {
      setState(() {
        _selectedId = null;
        _feedback = 'This request is not available in your Driver account.';
      });
      return;
    }
    await _refreshDetail();
  }

  @override
  void didUpdateWidget(covariant MyRequestsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.returnRequestId != null &&
        widget.returnRequestRevision != oldWidget.returnRequestRevision) {
      final id = widget.returnRequestId!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current) unawaited(_openReturnedRequest(id));
      });
    }
  }

  Future<void> _openReturnedRequest(int id) async {
    if (!_current ||
        _performingAction ||
        _startingCheckout ||
        _cancelRequestId != null) {
      return;
    }
    setState(() {
      _selectedId = id;
      _detail = null;
      _requestTab = 2;
      _feedback = null;
      _detailError = null;
      _confirmation = null;
    });
    await _loadRequests();
    if (!_current || _selectedId != id) {
      return;
    }
    if (!_requests.any((item) => item.id == id)) {
      // A link never bypasses the signed-in Driver's ownership check.
      setState(() {
        _selectedId = null;
        _feedback = 'This request is not available in your Driver account.';
      });
      return;
    }
    await _refreshDetail();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (_appInForeground) unawaited(_refreshQuietly());
  }

  // Read-only foreground polling. Never repeats POST actions, interrupts
  // confirmations, or replaces the last good list on a temporary failure.
  Future<void> _refreshQuietly() async {
    if (!_current ||
        !_appInForeground ||
        !_hasLoaded ||
        _cardInteractionBusy ||
        _confirmation != null) {
      return;
    }
    _liveRefreshInFlight = true;
    try {
      final requests = await widget.service.listRequests();
      if (!_current || !_appInForeground || _performingAction) return;
      final selected = _selectedId;
      // A pending request moving into Active should not disappear from the
      // Driver's current New tab just as the garage accepts it.
      final newlyAccepted =
          _requestTab == 0 &&
          _requests.any(
            (previous) =>
                driverRequestTabForStatus(previous.status) == 0 &&
                requests.any(
                  (updated) =>
                      updated.id == previous.id &&
                      driverRequestTabForStatus(updated.status) == 1 &&
                      updated.provider != null,
                ),
          );
      DriverRequestInfo? detail;
      if (selected != null && requests.any((r) => r.id == selected)) {
        detail = await widget.service.requestDetail(selected);
      }
      if (!_current || !_appInForeground || _performingAction) return;
      setState(() {
        _requests = requests;
        _hasLoaded = true;
        _listError = null;
        if (newlyAccepted) _requestTab = 1;
        if (detail != null && _selectedId == selected) {
          _replaceRequest(detail);
          _detailError = null;
          _requestTab = driverRequestTabForStatus(detail.status);
        }
      });
    } catch (_) {
      // Preserve last verified results during transient errors.
    } finally {
      _liveRefreshInFlight = false;
    }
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
    // A verified settlement supersedes the temporary browser-return hint.
    if (updated.isPaid && _paymentNoticeRequestId == updated.id) {
      _feedback = null;
      _paymentNoticeRequestId = null;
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
      setState(() {
        _replaceRequest(updated);
        _requestTab = driverRequestTabForStatus(updated.status);
      });
    } catch (_) {
      if (_current && _selectedId == id) {
        setState(
          () => _detailError = 'Could not refresh this request. Check your connection and try again.',
        );
      }
    } finally {
      if (_current) {
        setState(() => _loadingDetail = false);
      }
    }
  }

  /// Only an explicit Driver tap starts this mutation; resume refresh is GET-only.
  Future<void> _openPayment(DriverRequestInfo request) async {
    if (!_current ||
        _cardInteractionBusy ||
        _confirmation != null ||
        _selectedId != request.id ||
        _detailError != null ||
        !request.canStartCheckout) {
      return;
    }
    setState(() {
      _startingCheckout = true;
      _feedback = null;
      _paymentNoticeRequestId = null;
    });
    widget.onActionBusyChanged(true);
    try {
      final link = await widget.service.createCheckout(request.id);
      if (!_current || _selectedId != request.id) {
        return;
      }
      final opened =
          await (widget.openCheckout?.call(link) ??
              launchUrl(link, mode: LaunchMode.externalApplication));
      if (!_current || _selectedId != request.id) {
        return;
      }
      setState(() {
        _paymentNoticeRequestId = request.id;
        _feedback = opened
            ? 'Payment page opened. Return to RoadAssist to check the '
                  'verified status. Don’t pay again until it updates.'
            : 'Could not open the payment browser. Check the payment '
                  'status before trying again.';
      });
    } catch (_) {
      if (!_current || _selectedId != request.id) {
        return;
      }
      setState(() {
        _paymentNoticeRequestId = request.id;
        _feedback =
            'Checkout could not be confirmed. Check payment status '
            'before starting another payment.';
      });
    } finally {
      if (_current) {
        setState(() => _startingCheckout = false);
        widget.onActionBusyChanged(false);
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

  Future<void> _retryMatching(DriverRequestInfo request) async {
    final original = request.matching;

    if (!_current ||
        _cardInteractionBusy ||
        _confirmation != null ||
        !request.canCancel ||
        original == null ||
        !original.canRetry) {
      return;
    }

    final key = 'retry:${request.id}:${original.revision}';
    if (_attemptedActions.contains(key)) return;

    setState(() {
      _performingAction = true;
      _retryingRequestId = request.id;
      _feedback = null;
    });

    widget.onActionBusyChanged(true);
    var dispatched = false;

    try {
      if (!_current) return;

      // Verify the latest server state before sending another offer round.
      final fresh = await widget.service.requestDetail(request.id);
      if (!_current) return;

      setState(() => _replaceRequest(fresh));

      final latest = fresh.matching;
      if (!fresh.canCancel ||
          latest == null ||
          !latest.canRetry ||
          latest.revision != original.revision) {
        setState(() {
          _feedback =
              'The request changed. Review its latest provider-search status.';
        });
        return;
      }

      if (!_current) return;

      _attemptedActions.add(key);
      dispatched = true;

      final updated = await widget.service.retryMatching(
        request.id,
        expectedRevision: latest.revision,
      );

      if (!_current) return;

      setState(() {
        _replaceRequest(updated);
        _feedback =
            'The provider search was recorded. '
            'Check the current request status below.';
      });
    } catch (error) {
      if (!_current) return;

      if (!dispatched) {
        setState(() {
          _feedback =
              'Could not verify the request. Check the connection and retry.';
        });
      } else {
        try {
          final latest = await widget.service.requestDetail(request.id);
          if (!_current) return;

          final advanced = (latest.matching?.revision ?? 0) > original.revision;

          final rejected =
              error is ApiException &&
              {400, 401, 403, 404, 409}.contains(error.statusCode);

          setState(() {
            _replaceRequest(latest);

            if (advanced) {
              _feedback = 'The latest provider-search status has been loaded.';
            } else if (rejected) {
              _attemptedActions.remove(key);
              _feedback =
                  'Another search was not started. Review the updated status.';
            } else {
              _feedback =
                  'The search outcome is uncertain. Refresh requests '
                  'to check it. This attempt will not be sent again '
                  'from this screen.';
            }
          });
        } catch (_) {
          if (!_current) return;

          setState(() {
            _feedback =
                'The search outcome is uncertain. Refresh requests '
                'to check it. This attempt will not be sent again '
                'from this screen.';
          });
        }
      }
    } finally {
      if (_current) {
        setState(() {
          _performingAction = false;
          _retryingRequestId = null;
        });
        widget.onActionBusyChanged(false);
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
          : await widget.service.confirmCompletion(
              request.id,
              reviewedServiceCharge: request.finalServiceCharge,
              reviewedServiceChargeRevision: request.hasRecordedCharge
                  ? request.serviceChargeRevision
                  : null,
            );

      // Guard 1: successful POST publication.
      if (!_ownsAction(request, action)) {
        return;
      }

      setState(() {
        _replaceRequest(updated);
        _requestTab = driverRequestTabForStatus(updated.status);
        _feedback = action == 'cancel'
            ? 'The server confirmed this request was cancelled.'
            : 'The server confirmed completion. Open My Requests to pay '
                  'the final service charge securely.';
      });
    } catch (error) {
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
          _requestTab = driverRequestTabForStatus(latest.status);

          if (latest.status == expectedStatus) {
            _feedback =
                'The latest server status confirms this action succeeded.';
          } else if (action == 'cancel' && !latest.canCancel) {
            _feedback =
                'This request can no longer be cancelled because its server '
                'status has changed. Review the updated status.';
          } else if (action == 'complete' &&
              error is ApiException &&
              error.statusCode == 409 &&
              latest.canConfirmCompletion &&
              latest.hasRecordedCharge &&
              latest.serviceChargeRevision != request.serviceChargeRevision) {
            // A confirmed HTTP 409 plus an authoritative GET with a DIFFERENT
            // revision means this is a new review intent, not an automatic
            // replay of the original completion POST.
            _attemptedActions.remove(key);
            _feedback =
                'The garage updated the charge. Review the latest amount and '
                'work summary before choosing Confirm again.';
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

  // Django keeps `completed` for confirmed service work, independently of
  // the payment workflow. Do not misrepresent unpaid work as a paid request.
  String _visibleRequestStatus(DriverRequestInfo request) => request.isPaid
      ? 'Paid'
      : request.isNoCharge
      ? 'No payment required'
      : request.isCompletedAwaitingPayment
      ? 'Payment pending'
      : request.status == 'completed' && request.paymentStatus == 'unavailable'
      ? 'Payment unavailable'
      : driverRequestFriendlyStatus(request.status, request.statusLabel);

  Widget _status(DriverRequestInfo request) {
    final label = _visibleRequestStatus(request);
    // Explicit status text always accompanies color: payment is server-owned.
    final (background, foreground, border) =
        requestProgressStatusColors(request.status) ??
        (switch (label.toLowerCase()) {
      'paid' => (
        const Color(0xFFDFF4E6),
        const Color(0xFF155D35),
        const Color(0xFF9DCEAC),
      ),
      'cancelled' || 'canceled' => (
        const Color(0xFFFCE6EA),
        const Color(0xFF94263A),
        const Color(0xFFE8ADB7),
      ),
      'pending response' => (
        const Color(0xFFFFE2AA),
        const Color(0xFF714500),
        const Color(0xFFD6A152),
      ),
      'payment pending' => (
        const Color(0xFFFFF1D9),
        const Color(0xFF78500B),
        const Color(0xFFE9C785),
      ),
      'payment unavailable' => (
        const Color(0xFFF2E8F7),
        const Color(0xFF674078),
        const Color(0xFFD0B4DC),
      ),
      'no payment required' => (
        const Color(0xFFE5F3ED),
        const Color(0xFF265E4E),
        const Color(0xFFAACDBD),
      ),
      _ => (
        Theme.of(context).colorScheme.surfaceContainerHigh,
        Theme.of(context).colorScheme.onSurface,
        Theme.of(context).colorScheme.outlineVariant,
      ),
    });

    return Chip(
      key: Key('driver_request_status_${request.id}'),
      label: Text(label, softWrap: true),
      backgroundColor: background,
      labelStyle: TextStyle(color: foreground, fontWeight: FontWeight.w700),
      side: BorderSide(color: border),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      visualDensity: VisualDensity.compact,
    );
  }

  // Never expose a garage number while an offer is pending or a request is
  // cancelled. The authenticated server must supply the accepted provider.
  bool _mayDisplayAcceptedProvider(DriverRequestInfo request) =>
      request.provider != null &&
      request.status != 'requested' &&
      request.status != 'matched' &&
      request.status != 'cancelled';

  Future<void> _openProviderDialer(DriverRequestInfo request) async {
    if (!_current || !_mayDisplayAcceptedProvider(request)) return;
    final phone = request.provider!.phone;
    if (normalizeDialablePhoneNumber(phone) == null) return;

    final opened = await openPhoneDialer(phone);
    if (!_current || opened) return;
    setState(
      () => _feedback =
          'Could not open the Phone app. Check that a dialer is installed.',
    );
  }

  Future<void> _openMechanicDialer(DriverRequestInfo request) async {
    if (!_current || _cardInteractionBusy) return;
    final mechanic = request.assignedMechanic;
    if (mechanic == null ||
        normalizeDialablePhoneNumber(mechanic.phone) == null) {
      return;
    }
    final opened = await openPhoneDialer(mechanic.phone);
    if (!_current || opened) return;
    setState(() => _feedback =
        'Could not open the Phone app. Check that a dialer is installed.');
  }

  Future<void> _openMechanicTracking(DriverRequestInfo request) async {
    if (!_current || _cardInteractionBusy || request.status != 'on_the_way') {
      return;
    }
    final raw = request.assignedMechanic?.liveLocationUrl;
    if (raw == null) return;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.scheme != 'https' ||
        !const {'maps.app.goo.gl', 'maps.google.com',
          'www.google.com', 'google.com'}.contains(uri.host) ||
        uri.path.isEmpty || uri.userInfo.isNotEmpty || uri.hasPort) {
      if (_current) {
        setState(() => _feedback =
            'The tracking link could not be verified. Call the mechanic instead.');
      }
      return;
    }
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!_current || opened) return;
    } catch (_) {
      if (!_current) return;
    }
    setState(() => _feedback =
        'Could not open live location. Call the mechanic instead; '
        'request status updates will continue.');
  }

  Widget _assignedMechanicPanel(
    DriverRequestInfo request, {
    bool completedDetails = false,
  }) {
    final mechanic = request.assignedMechanic;
    final activeJob = const {'accepted', 'on_the_way', 'arrived', 'in_progress'}
        .contains(request.status);
    if (mechanic == null ||
        !(activeJob || (completedDetails && request.status == 'completed'))) {
      return const SizedBox.shrink();
    }
    final canTrack = !completedDetails && request.status == 'on_the_way' &&
        mechanic.liveLocationUrl != null &&
        mechanic.liveLocationUrl!.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(),
          Text('Assigned Mechanic',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CircleAvatar(
                radius: 21,
                backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                child: Icon(
                  Icons.engineering_outlined,
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      mechanic.name,
                      key: Key('driver_assigned_mechanic_name_${request.id}'),
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Tooltip(
                      message: 'Open Phone app for ${mechanic.phone}',
                      child: TextButton.icon(
                        key: Key('driver_call_mechanic_${request.id}'),
                        onPressed: _cardInteractionBusy ||
                                normalizeDialablePhoneNumber(mechanic.phone) == null
                            ? null
                            : () => unawaited(_openMechanicDialer(request)),
                        style: TextButton.styleFrom(
                          alignment: Alignment.centerLeft,
                          minimumSize: const Size(0, 48),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                        ),
                        icon: const Icon(Icons.call_outlined, size: 19),
                        label: Text(
                          mechanic.phone,
                          key: Key('driver_assigned_mechanic_phone_${request.id}'),
                          softWrap: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (canTrack) ...[
            FilledButton.icon(
              key: Key('driver_track_mechanic_${request.id}'),
              onPressed: _cardInteractionBusy
                  ? null : () => unawaited(_openMechanicTracking(request)),
              icon: const Icon(Icons.map_outlined),
              label: const Text('Track Mechanic'),
            ),
            const SizedBox(height: 8),
          ],
          if (!completedDetails)
            Text(
              'Location not updating? Call the mechanic. '
              'Request status updates will continue here.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }

  Widget _acceptedProviderContact(DriverRequestInfo request) {
    final provider = request.provider!;
    final phone = provider.phone.trim();
    final canDial = normalizeDialablePhoneNumber(phone) != null;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Your garage', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              RequestProfilePhoto(
                imageUrl: provider.profileImageUrl,
                displayName: provider.name,
                semanticLabel: 'Accepted garage operator photo',
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      provider.name,
                      key: Key('driver_request_provider_name_${request.id}'),
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    if (canDial)
                      Tooltip(
                        message: 'Open Phone app for $phone',
                        child: TextButton.icon(
                          key: Key(
                            'driver_request_call_provider_${request.id}',
                          ),
                          onPressed: _cardInteractionBusy
                              ? null
                              : () => unawaited(_openProviderDialer(request)),
                          style: TextButton.styleFrom(
                            alignment: Alignment.centerLeft,
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(vertical: 6),
                          ),
                          icon: const Icon(Icons.call_outlined, size: 19),
                          label: Text(phone, softWrap: true),
                        ),
                      )
                    else
                      Text(
                        'Phone number unavailable',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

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

  Widget _matchingPanel(DriverRequestInfo request) {
    final matching = request.matching;

    if (!request.canCancel || matching == null) {
      return const SizedBox.shrink();
    }

    final busy = _retryingRequestId == request.id;
    final attempted = _attemptedActions.contains(
      'retry:${request.id}:${matching.revision}',
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              matching.heading,
              key: Key('driver_matching_heading_${request.id}'),
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            matching.message,
            key: Key('driver_matching_message_${request.id}'),
          ),
          if (matching.canRetry) ...[
            const SizedBox(height: 10),
            FilledButton.icon(
              key: Key('driver_request_retry_${request.id}'),
              style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
              onPressed:
                  _cardInteractionBusy || _confirmation != null || attempted
                  ? null
                  : () => unawaited(_retryMatching(request)),
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
              label: Text(busy ? 'Searching…' : 'Submit again'),
            ),
          ],
          if (attempted && !busy) ...[
            const SizedBox(height: 6),
            Text(
              'This attempt has already been sent. Refresh requests '
              'to check its outcome.',
              key: Key('driver_request_retry_locked_${request.id}'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _requestCard(DriverRequestInfo request) {
    final theme = Theme.of(context);
    final secondaryColor = theme.colorScheme.onSurfaceVariant;
    final vehicleLabel = request.vehicleLabel.trim();

    return Card(
      key: Key('driver_request_card_${request.id}'),
      margin: const EdgeInsets.only(bottom: 18),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Keep the heading readable while anchoring the registered
            // vehicle-type icon to the upper-right on every request card.
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    request.assistanceType == null
                        ? 'Assistance type not recorded'
                        : request.assistanceLabel,
                    key: Key('driver_request_heading_${request.id}'),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                RequestVehicleIcon(
                  key: Key('driver_request_vehicle_icon_${request.id}'),
                  vehicleType: request.vehicleType,
                ),
              ],
            ),
            const SizedBox(height: 5),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: _status(request),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  requestVehicleIconData(request.vehicleType),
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
            RequestUrgencyBadge(value: request.urgency),
            BreakdownLocationPanel(
              location: request.breakdownLocationLabel,
              locationKey: Key('driver_request_location_${request.id}'),
            ),
            if (_mayDisplayAcceptedProvider(request))
              _acceptedProviderContact(request)
            else
              const SizedBox(height: 12),
            _assignedMechanicPanel(request),
            _matchingPanel(request),
            _requestActions(request),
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

  // Keep the backend's audit note intact. Only its presentation is split
  // into the correction summary and a readable indented Reason sub-point.
  Widget _statusHistoryEntry(DriverRequestEvent entry) {
    final note = driverRequestHistoryNote(entry.status, entry.note);
    final correction = note.startsWith('Final service charge corrected:');
    final separator = correction ? note.indexOf(' Reason: ') : -1;
    final hasReason =
        separator >= 0 &&
        note.substring(separator + ' Reason: '.length).trim().isNotEmpty;
    final description = hasReason ? note.substring(0, separator) : note;
    final reason = hasReason
        ? note.substring(separator + ' Reason: '.length).trim()
        : null;
    final historyLabel = entry.status == 'completed'
        ? 'Service confirmed'
        : driverRequestHistoryLabel(entry.status, entry.label);

    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$historyLabel · ${_date(entry.timestamp)}',
              style: const TextStyle(fontWeight: FontWeight.w600),
              textAlign: TextAlign.start,
            ),
            if (description.isNotEmpty)
              Text(description, textAlign: TextAlign.start),
            if (reason != null)
              Padding(
                padding: const EdgeInsets.only(left: 12, top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('• '),
                    Expanded(child: Text('Reason: $reason')),
                  ],
                ),
              ),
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
        if (_detailError != null ||
            (_feedback != null &&
                (_feedback!.contains('could not be confirmed') ||
                    _feedback!.contains('outcome is uncertain'))))
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('driver_request_refresh_detail'),
              onPressed: _cardInteractionBusy ? null : _refreshDetail,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ),
        if (detail != null && detail.id == requestId) ...[
          const SizedBox(height: 12),
          _line('Issue', '${detail.categoryName}\n${detail.issueDescription}'),
          _line('Assistance', detail.assistanceLabel),
          const SizedBox(height: 4),
          BreakdownLocationPanel(
            location: detail.breakdownLocationLabel,
            locationKey: Key('driver_request_detail_location_${detail.id}'),
          ),
          const SizedBox(height: 10),
          _line('Landmark', detail.address),
          _line('Notes', detail.driverNotes),
          _line('Current status', _visibleRequestStatus(detail)),
          // Identity and tap-to-call contact are already visible above the
          // View details button. Show additional garage information here only.
          if (!_mayDisplayAcceptedProvider(detail))
            const Text(
              'No provider has accepted this request yet.',
              key: Key('driver_request_no_provider'),
            )
          else ...[
            const SizedBox(height: 8),
            _line(
              'Type / area',
              '${detail.provider!.type} · ${detail.provider!.area}',
            ),
            if (detail.provider!.address.isNotEmpty)
              _line('Business address', detail.provider!.address),
          ],
          // Historical job contact is read-only and lives inside View details.
          // Never offer a tracking link or travelling-location guidance here.
          if (detail.status == 'completed' && detail.assignedMechanic != null)
            _assignedMechanicPanel(detail, completedDetails: true),
          if (detail.status == 'awaiting_driver_confirmation' ||
              detail.status == 'completed') ...[
            const SizedBox(height: 12),
            Text(
              'Service charge and work summary',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              detail.formattedServiceCharge,
              key: Key('driver_request_charge_${detail.id}'),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (detail.hasRecordedCharge) ...[
              const SizedBox(height: 6),
              _line('Work performed', detail.workSummary),
              const SizedBox(height: 8),
              // Charge correction guidance is relevant before confirmation,
              // not after the Driver has confirmed completed work.
              if (detail.status == 'awaiting_driver_confirmation')
                Text(
                  'If the amount is incorrect, contact the garage and ask '
                  'for a correction before confirming the completed work.',
                  // Preserve the existing widget key for pre-confirmation tests.
                  key: Key('driver_request_charge_revision_${detail.id}'),
                ),
            ] else
              const Text(
                'This historical job has no recorded charge. '
                'Confirm only if the service was completed.',
              ),
          ],
          if (detail.isCompletedAwaitingPayment) ...[
            const SizedBox(height: 8),
            const Text(
              'Payment pending. You can request assistance again once payment is verified.',
              key: Key('driver_request_payment_pending'),
            ),
            if (_paymentNoticeRequestId == detail.id && _feedback != null) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      _feedback!,
                      key: const Key('driver_request_action_feedback'),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('driver_request_check_payment_status'),
                onPressed: _cardInteractionBusy ? null : _refreshDetail,
                icon: const Icon(Icons.refresh),
                label: const Text('Check payment status'),
              ),
            ],
            if (detail.canStartCheckout) ...[
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const Key('driver_request_pay_button'),
                onPressed:
                    _cardInteractionBusy ||
                        _confirmation != null ||
                        _detailError != null ||
                        _selectedId != detail.id
                    ? null
                    : () => unawaited(_openPayment(detail)),
                icon: _startingCheckout
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.lock_outline),
                label: Text(
                  _startingCheckout ? 'Opening checkout…' : 'Pay Securely',
                ),
              ),
            ],
          ],
          if (detail.isNoCharge) ...[
            const SizedBox(height: 8),
            const Text('No payment needed for this service.'),
          ],
          if (detail.status == 'completed' &&
              detail.paymentStatus == 'unavailable') ...[
            const SizedBox(height: 8),
            const Text(
              'This historical request has no charge available for '
              'online payment. Please contact an administrator.',
            ),
          ],
          if (!_cardInteractionBusy &&
              _detailError == null &&
              _selectedId == detail.id &&
              _confirmation == null &&
              detail.canConfirmCompletion &&
              !_attemptedActions.contains('${detail.id}:complete')) ...[
            const SizedBox(height: 18),
            FilledButton.icon(
              key: const Key('driver_request_complete_button'),
              onPressed: () => _ask(detail, 'complete'),
              icon: const Icon(Icons.check_circle_outline),
              label: const Text('Confirm provider finished the work'),
            ),
          ],
          if (_confirmation == 'complete') ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline,
                  key: const Key('driver_request_confirmation_info_icon'),
                  color: Theme.of(context).colorScheme.primary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    detail.hasRecordedCharge
                        ? 'Confirm that the garage completed the work and that '
                              'you reviewed ${detail.formattedServiceCharge}. '
                              'This does not make a payment.'
                        : 'Has the provider finished the work? Confirm only after the work is complete.',
                    key: const Key('driver_request_action_confirmation'),
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF173B45),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FilledButton(
                  key: const Key('driver_request_confirm_action'),
                  onPressed: _performingAction
                      ? null
                      : () => _perform(detail, 'complete'),
                  child: const Text('Yes, confirm completion'),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    key: const Key('driver_request_keep_button'),
                    onPressed: () => setState(() => _confirmation = null),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 48),
                    ),
                    icon: const Icon(Icons.arrow_back_outlined, size: 20),
                    label: const Text('Go back'),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          ExpansionTile(
            key: Key('driver_request_history_${detail.id}'),
            title: Text('Status history (${detail.history.length})'),
            tilePadding: EdgeInsets.zero,
            expandedAlignment: Alignment.centerLeft,
            children: [
              if (detail.history.isEmpty)
                const SizedBox(
                  width: double.infinity,
                  child: Text('No status changes have been recorded yet.'),
                )
              else
                for (final entry in detail.history) _statusHistoryEntry(entry),
            ],
          ),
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
    _liveRefreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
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
          Semantics(
            header: true,
            child: Text(
              'My Requests',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(
                Icons.sync,
                size: 16,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  'Updates automatically while you’re here',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_listError != null)
            OutlinedButton.icon(
              key: const Key('driver_requests_refresh'),
              onPressed: _cardInteractionBusy ? null : _refreshAll,
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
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
          if (_feedback != null &&
              (_paymentNoticeRequestId == null ||
                  _selectedId != _paymentNoticeRequestId ||
                  _detail == null ||
                  !_detail!.isCompletedAwaitingPayment)) ...[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _feedback!,
                    key: const Key('driver_request_action_feedback'),
                  ),
                ),
              ),
            ),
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
          if (_hasLoaded && _requests.isNotEmpty) ...[
            const SizedBox(height: 12),
            IgnorePointer(
              ignoring: _cardInteractionBusy,
              child: DefaultTabController(
                key: ValueKey('driver_requests_tab_$_requestTab'),
                length: 3,
                initialIndex: _requestTab,
                child: TabBar(
                  key: const Key('driver_requests_tab_bar'),
                  isScrollable: false,
                  onTap: (index) {
                    if (_cardInteractionBusy || index == _requestTab) return;
                    setState(() {
                      _requestTab = index;
                      _selectedId = null;
                      _detail = null;
                      _detailError = null;
                      _confirmation = null;
                      _feedback = null;
                    });
                  },
                  tabs: [
                    Tab(
                      text:
                          'New (${_requests.where((r) => driverRequestTabForStatus(r.status) == 0).length})',
                    ),
                    Tab(
                      text:
                          'Active (${_requests.where((r) => driverRequestTabForStatus(r.status) == 1).length})',
                    ),
                    Tab(
                      text:
                          'Done (${_requests.where((r) => driverRequestTabForStatus(r.status) == 2).length})',
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (!_requests.any(
              (r) => driverRequestTabForStatus(r.status) == _requestTab,
            ))
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(switch (_requestTab) {
                    0 => 'No requests waiting for a garage.',
                    1 => 'No active assistance requests.',
                    _ => 'No completed or cancelled requests yet.',
                  }),
                ),
              ),
            for (final request in _visibleRequests()) _requestCard(request),
          ],
        ],
      ),
    );
  }
}
