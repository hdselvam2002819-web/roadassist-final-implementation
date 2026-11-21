import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/vehicle_model.dart';
import '../../services/api_exception.dart';
import '../../services/vehicle_service.dart';
import '../../state/session_controller.dart';
import 'vehicle_form_screen.dart';

class MyVehiclesScreen extends StatefulWidget {
  const MyVehiclesScreen({required this.scope, super.key});

  final ProfileAccountScope scope;

  @override
  State<MyVehiclesScreen> createState() => _MyVehiclesScreenState();
}

class _MyVehiclesScreenState extends State<MyVehiclesScreen>
    with WidgetsBindingObserver {
  List<VehicleModel> _vehicles = [];
  bool _started = false;
  bool _busy = false;
  bool _needsRefresh = true;
  int _generation = 0;
  // Background vehicle checks are read-only. Never update an open editor or
  // an archive/restore confirmation, and never replace an in-flight mutation.
  Timer? _vehicleRefreshTimer;
  bool _appInForeground = true;
  bool _quietRefreshInFlight = false;
  static const _vehicleRefreshEvery = Duration(seconds: 60);

  Object? _editor;
  VehicleModel? _editingVehicle;
  VehicleModel? _confirmation;

  String? _error;
  String? _notice;

  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _feedbackSnackBar;

  bool get _current {
    if (!mounted) {
      return false;
    }

    final session = context.read<SessionController>();

    return session.isProfileAccountScopeCurrent(widget.scope) &&
        session.currentUser?.role == 'driver';
  }

  bool _owns(int generation) => _current && generation == _generation;

  void _showTemporaryMessage(String message) {
    if (!_current) return;

    try {
      final messenger = ScaffoldMessenger.maybeOf(context);

      if (messenger == null || !messenger.mounted) {
        setState(() => _notice = message);
        return;
      }

      messenger.removeCurrentSnackBar();

      final feedback = messenger.showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
        ),
      );

      _feedbackSnackBar = feedback;

      unawaited(
        feedback.closed.then<void>((_) {
          if (identical(_feedbackSnackBar, feedback)) {
            _feedbackSnackBar = null;
          }
        }),
      );
    } catch (_) {
      if (_current) {
        setState(() => _notice = message);
      }
    }
  }

  void _dismissFeedback() {
    final feedback = _feedbackSnackBar;
    _feedbackSnackBar = null;

    if (feedback != null) {
      try {
        feedback.close();
      } catch (_) {
        // A dismissed Snackbar must not interrupt cleanup.
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _vehicleRefreshTimer = Timer.periodic(_vehicleRefreshEvery, (_) {
      unawaited(_refreshQuietly());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (!_appInForeground ||
        !_current ||
        _busy ||
        _editor != null ||
        _confirmation != null) {
      return;
    }
    if (_needsRefresh) {
      unawaited(_load());
    } else {
      unawaited(_refreshQuietly());
    }
  }

  /// Verify the current list silently while the Driver is viewing vehicles.
  /// A failed read leaves the last confirmed list in place. A server-side
  /// mutation is never retried by this method.
  Future<void> _refreshQuietly() async {
    if (!_current ||
        !_appInForeground ||
        !_started ||
        _busy ||
        _needsRefresh ||
        _editor != null ||
        _confirmation != null ||
        _quietRefreshInFlight) {
      return;
    }

    final generation = _generation;
    final service = context.read<VehicleService>();
    _quietRefreshInFlight = true;
    try {
      final latest = await service.listVehicles();
      if (!_owns(generation) ||
          !_appInForeground ||
          _busy ||
          _needsRefresh ||
          _editor != null ||
          _confirmation != null) {
        return;
      }
      setState(() => _vehicles = latest);
    } catch (_) {
      // This check is only background reconciliation. Preserve existing data.
      // A visible Try again action remains available if an authoritative
      // initial or post-mutation verification failed.
    } finally {
      _quietRefreshInFlight = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (!_started) {
      _started = true;
      _scheduleLoad();
    }
  }

  void _scheduleLoad() {
    final scope = widget.scope;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current && identical(scope, widget.scope)) {
        unawaited(_load());
      }
    });
  }

  @override
  void didUpdateWidget(covariant MyVehiclesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.scope, widget.scope)) {
      _dismissFeedback();
      _generation++;
      _vehicles = [];
      _busy = false;
      _needsRefresh = true;
      _editor = null;
      _editingVehicle = null;
      _confirmation = null;
      _error = null;
      _notice = null;
      _scheduleLoad();
    }
  }

  Future<void> _load({String? notice}) async {
    if (!_current || _busy || _editor != null) {
      return;
    }

    final service = context.read<VehicleService>();
    final generation = ++_generation;

    setState(() {
      _busy = true;
      _needsRefresh = true;
      _confirmation = null;
      _error = null;
      _notice = notice;
    });

    try {
      final vehicles = await service.listVehicles();

      if (_owns(generation)) {
        setState(() {
          _vehicles = vehicles;
          _needsRefresh = false;
        });
      }
    } on ApiException catch (error) {
      if (_owns(generation)) {
        setState(() {
          _error = switch (error.statusCode) {
            401 => 'Your session could not be renewed. Please sign in again.',
            403 => 'Driver access is required to view vehicles.',
            _ =>
              'Vehicles could not be loaded. Check your connection and retry.',
          };
        });
      }
    } catch (_) {
      if (_owns(generation)) {
        setState(() {
          _error = 'Vehicles could not be loaded safely. Please retry.';
        });
      }
    } finally {
      if (_owns(generation)) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  void _openEditor(VehicleModel? vehicle) {
    if (!_current || _busy || _needsRefresh || _editor != null) {
      return;
    }

    setState(() {
      _editor = Object();
      _editingVehicle = vehicle;
      _confirmation = null;
      _error = null;
      _notice = null;
    });
  }

  void _closeEditor(Object editor, {bool refresh = false, String? notice}) {
    if (!_current || !identical(_editor, editor)) {
      return;
    }

    setState(() {
      _editor = null;
      _editingVehicle = null;
      _notice = null;
    });

    if (notice != null) {
      _showTemporaryMessage(notice);
    }

    if (refresh) {
      unawaited(_load());
    }
  }

  void _askStatusChange(VehicleModel vehicle) {
    if (!_current || _busy || _needsRefresh || _editor != null) {
      return;
    }

    setState(() {
      _confirmation = vehicle;
      _error = null;
      _notice = null;
    });
  }

  Future<void> _changeStatus(VehicleModel vehicle) async {
    if (!_current ||
        _busy ||
        _needsRefresh ||
        !identical(_confirmation, vehicle)) {
      return;
    }

    final service = context.read<VehicleService>();
    final generation = ++_generation;
    final active = !vehicle.isActive;

    setState(() {
      _busy = true;
      _confirmation = null;
      _error = null;
      _notice = null;
    });

    try {
      final updated = await service.setActive(vehicle.id, active);

      if (_owns(generation)) {
        setState(() {
          _vehicles = [
            for (final item in _vehicles)
              if (item.id == updated.id) updated else item,
          ];
          _notice = null;
        });

        _showTemporaryMessage(
          active
              ? 'Vehicle restored successfully.'
              : 'Vehicle archived successfully.',
        );
      }
    } on ApiException catch (error) {
      if (_owns(generation)) {
        setState(() {
          _needsRefresh = true;
          _error = switch (error.statusCode) {
            401 =>
              'This change was not authorized and was not retried. '
                  'Check vehicles again before trying again.',
            403 => 'You do not have permission to change this vehicle.',
            404 => 'This vehicle is no longer available. Check vehicles again.',
            429 => 'Too many requests. Wait, then check vehicles again.',
            400 => 'The change was rejected. Refresh vehicles and try again.',
            _ =>
              'The status change was not confirmed. It may already have '
                  'been applied. Check vehicles again before trying again.',
          };
        });
      }
    } catch (_) {
      if (_owns(generation)) {
        setState(() {
          _needsRefresh = true;
          _error =
              'The status change was not confirmed. '
              'Check vehicles again before trying again.';
        });
      }
    } finally {
      if (_owns(generation)) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Widget _button(String label, String id, VoidCallback? action) {
    return OutlinedButton(
      key: Key(id),
      onPressed: action,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 52),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      ),
      child: Text(label, softWrap: true),
    );
  }

  Widget _vehicleCard(VehicleModel vehicle) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final confirming = identical(_confirmation, vehicle);
    final canChange = !_busy && !_needsRefresh && _confirmation == null;

    return Container(
      key: ValueKey('vehicle_${vehicle.id}'),
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  vehicle.registrationNumber,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Icon(
                Icons.directions_car_outlined,
                key: Key('vehicle_card_icon_${vehicle.id}'),
                color: const Color(0xFF0A6170),
                size: 28,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text('${vehicle.make} ${vehicle.model}'),
          const SizedBox(height: 8),
          Text(
            '${vehicle.year} · ${vehicle.vehicleTypeLabel} · '
            '${vehicle.fuelTypeLabel}',
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              key: Key('vehicle_status_badge_${vehicle.id}'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: vehicle.isActive
                    ? const Color(0xFFD7ECCB)
                    : const Color(0xFFF0EDF6),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: vehicle.isActive
                      ? const Color(0xFF82B77F)
                      : const Color(0xFFCEC4DD),
                ),
              ),
              child: Text(
                vehicle.isActive ? 'Active' : 'Archived',
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: vehicle.isActive
                      ? const Color(0xFF215E2C)
                      : const Color(0xFF654B80),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (confirming) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline,
                  color: colors.primary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    vehicle.isActive
                        ? 'Archive this vehicle? Its history will be kept, but it '
                            'cannot be selected for new breakdown reports.'
                        : 'Restore this vehicle for future breakdown reports?',
                    key: Key('vehicle_status_confirmation_${vehicle.id}'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                _button(
                  vehicle.isActive ? 'Confirm archive' : 'Confirm restore',
                  'vehicle_confirm_${vehicle.id}',
                  !_busy ? () => unawaited(_changeStatus(vehicle)) : null,
                ),
                _button(
                  'Cancel',
                  'vehicle_cancel_status_${vehicle.id}',
                  !_busy
                      ? () {
                          if (_current) {
                            setState(() {
                              _confirmation = null;
                            });
                          }
                        }
                      : null,
                ),
              ],
            ),
          ] else
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                _button(
                  'Edit',
                  'vehicle_edit_${vehicle.id}',
                  canChange ? () => _openEditor(vehicle) : null,
                ),
                _button(
                  vehicle.isActive ? 'Archive' : 'Restore',
                  'vehicle_status_${vehicle.id}',
                  canChange ? () => _askStatusChange(vehicle) : null,
                ),
              ],
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<SessionController>();
    final theme = Theme.of(context);

    if (!session.isProfileAccountScopeCurrent(widget.scope) ||
        session.currentUser?.role != 'driver') {
      return const SizedBox.shrink();
    }

    final editor = _editor;

    if (editor != null) {
      return VehicleFormScreen(
        key: ObjectKey(editor),
        scope: widget.scope,
        vehicle: _editingVehicle,
        onCancel: () => _closeEditor(editor),
        onSaved: () =>
            _closeEditor(editor, refresh: true, notice: 'Vehicle saved.'),
        onRefreshRequested: () => _closeEditor(editor, refresh: true),
      );
    }

    final active = _vehicles.where((vehicle) => vehicle.isActive).toList();
    final archived = _vehicles.where((vehicle) => !vehicle.isActive).toList();

    return ConstrainedBox(
      key: const Key('my_vehicles_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'My Vehicles',
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 10),
          const Text('Add and manage vehicles. Archiving keeps past requests.'),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              FilledButton.icon(
                key: const Key('vehicle_add_button'),
                onPressed: !_busy && !_needsRefresh
                    ? () => _openEditor(null)
                    : null,
                icon: const Icon(Icons.add),
                label: const Text('Add vehicle'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 52),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 14,
                  ),
                ),
              ),
            ],
          ),
          if (_busy) ...[
            const SizedBox(height: 20),
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            const Text('Updating vehicles…'),
          ],
          if (_notice != null) ...[
            const SizedBox(height: 16),
            Semantics(liveRegion: true, child: Text(_notice!)),
          ],
          if (_error != null) ...[
            const SizedBox(height: 16),
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                key: const Key('vehicles_error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          ],
          if (_needsRefresh && !_busy) ...[
            const SizedBox(height: 12),
            const Text(
              'Vehicle information could not be verified. The records shown '
              'may be out of date. Check again before making changes.',
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: _button(
                'Try again',
                'vehicle_refresh_button',
                () => unawaited(_load()),
              ),
            ),
          ],
          const SizedBox(height: 20),
          Text(
            'Active Vehicles (${active.length})',
            style: theme.textTheme.titleLarge,
          ),
          if (active.isEmpty && !_busy && !_needsRefresh) ...[
            const SizedBox(height: 12),
            const Text('No active vehicles. Add one to get started.'),
          ],
          for (final vehicle in active) _vehicleCard(vehicle),
          const SizedBox(height: 24),
          Text(
            'Archived Vehicles (${archived.length})',
            style: theme.textTheme.titleLarge,
          ),
          if (archived.isEmpty && !_busy && !_needsRefresh) ...[
            const SizedBox(height: 12),
            const Text('No archived vehicles.'),
          ],
          for (final vehicle in archived) _vehicleCard(vehicle),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _vehicleRefreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _dismissFeedback();
    _generation++;
    _vehicles = [];
    _editor = null;
    _confirmation = null;
    super.dispose();
  }
}
