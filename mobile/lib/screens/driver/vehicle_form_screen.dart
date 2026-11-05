import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/vehicle_model.dart';
import '../../services/api_exception.dart';
import '../../services/vehicle_service.dart';
import '../../state/session_controller.dart';

class VehicleFormScreen extends StatefulWidget {
  const VehicleFormScreen({
    required this.scope,
    required this.onCancel,
    required this.onSaved,
    required this.onRefreshRequested,
    this.vehicle,
    super.key,
  });

  final ProfileAccountScope scope;
  final VehicleModel? vehicle;
  final VoidCallback onCancel;
  final VoidCallback onSaved;
  final VoidCallback onRefreshRequested;

  @override
  State<VehicleFormScreen> createState() => _VehicleFormScreenState();
}

class _VehicleFormScreenState extends State<VehicleFormScreen> {
  final _form = GlobalKey<FormState>();

  late final TextEditingController _registration;
  late final TextEditingController _make;
  late final TextEditingController _model;
  late final TextEditingController _year;

  late String _type;
  late String _fuel;

  bool _saving = false;
  bool _blocked = false;
  String? _error;
  Map<String, List<String>> _fieldErrors = {};

  bool get _current {
    if (!mounted) {
      return false;
    }

    final session = context.read<SessionController>();

    return session.isProfileAccountScopeCurrent(widget.scope) &&
        session.currentUser?.role == 'driver';
  }

  @override
  void initState() {
    super.initState();

    final vehicle = widget.vehicle;

    _registration = TextEditingController(
      text: vehicle?.registrationNumber ?? '',
    );
    _make = TextEditingController(text: vehicle?.make ?? '');
    _model = TextEditingController(text: vehicle?.model ?? '');
    _year = TextEditingController(text: vehicle?.year.toString() ?? '');
    _type = vehicle?.vehicleType ?? 'car';
    _fuel = vehicle?.fuelType ?? 'petrol';
  }

  void _changed(String field) {
    if (_fieldErrors.containsKey(field)) {
      setState(() {
        _fieldErrors.remove(field);
      });
    }
  }

  String? _required(String? value) {
    return value == null || value.trim().isEmpty
        ? 'This field is required.'
        : null;
  }

  String _failure(ApiException error) {
    return switch (error.statusCode) {
      400 => error.userMessage,
      401 =>
        'This save was not authorized and was not retried. '
            'Close the editor and refresh vehicles before trying again.',
      403 => 'You do not have permission to save this vehicle.',
      404 => 'This vehicle is no longer available. Refresh vehicles.',
      429 => 'Too many requests. Wait, then refresh vehicles.',
      _ =>
        'The save result could not be confirmed. The server may already '
            'have saved it. Close and refresh vehicles before trying again.',
    };
  }

  Future<void> _save() async {
    if (!_current || _saving || _blocked) {
      return;
    }

    setState(() {
      _fieldErrors = {};
      _error = null;
    });

    if (!_form.currentState!.validate()) {
      return;
    }

    final fields = <String, Object>{
      'registration_number': _registration.text.trim().toUpperCase().replaceAll(
        RegExp(r'\s+'),
        ' ',
      ),
      'make': _make.text.trim(),
      'model': _model.text.trim(),
      'year': int.parse(_year.text),
      'vehicle_type': _type,
      'fuel_type': _fuel,
    };

    final service = context.read<VehicleService>();
    final vehicle = widget.vehicle;

    setState(() {
      _saving = true;
    });

    var saved = false;

    try {
      if (vehicle == null) {
        await service.createVehicle(fields);
      } else {
        await service.updateVehicle(vehicle.id, fields);
      }

      if (_current) {
        saved = true;
      }
    } on ApiException catch (error) {
      if (_current) {
        setState(() {
          _fieldErrors = Map<String, List<String>>.from(error.fieldErrors);
          _error = _failure(error);
          _blocked = error.statusCode != 400;
        });
      }
    } catch (_) {
      if (_current) {
        setState(() {
          _blocked = true;
          _error =
              'The save result could not be confirmed. '
              'Close and refresh vehicles before trying again.';
        });
      }
    } finally {
      if (_current) {
        setState(() {
          _saving = false;
        });
      }
    }

    // Presentation callbacks are outside the API failure catch.
    if (saved && _current) {
      widget.onSaved();
    }
  }

  Widget _textField({
    required String label,
    required String field,
    required TextEditingController controller,
    required int maxLength,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
    String? Function(String?)? validator,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: TextFormField(
        key: Key('vehicle_$field'),
        controller: controller,
        enabled: !_saving && !_blocked,
        maxLength: maxLength,
        keyboardType: keyboardType,
        inputFormatters: inputFormatters,
        autovalidateMode: AutovalidateMode.onUserInteraction,
        validator: validator ?? _required,
        onChanged: (_) => _changed(field),
        decoration: InputDecoration(
          labelText: label,
          errorText: _fieldErrors[field]?.firstOrNull,
        ),
      ),
    );
  }

  Widget _dropdown(
    String label,
    String field,
    String value,
    Map<String, String> choices,
    ValueChanged<String> update,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: DropdownButtonFormField<String>(
        key: Key('vehicle_$field'),
        initialValue: value,
        isExpanded: true,
        isDense: false,
        itemHeight: null,
        decoration: InputDecoration(
          labelText: label,
          errorText: _fieldErrors[field]?.firstOrNull,
        ),
        items: [
          for (final entry in choices.entries)
            DropdownMenuItem(
              value: entry.key,
              child: Text(entry.value, softWrap: true),
            ),
        ],
        onChanged: _saving || _blocked
            ? null
            : (selected) {
                if (selected == null || !_current) {
                  return;
                }

                setState(() {
                  update(selected);
                  _fieldErrors.remove(field);
                });
              },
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

    return Form(
      key: _form,
      child: Column(
        key: const Key('vehicle_form_content'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              widget.vehicle == null ? 'Add vehicle' : 'Edit vehicle',
              style: theme.textTheme.headlineMedium,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Enter your vehicle details. '
            'Registration numbers must be unique.',
          ),
          if (widget.vehicle != null) ...[
            const SizedBox(height: 12),
            const Text(
              'Changes also appear wherever this vehicle is shown '
              'in existing request history.',
            ),
          ],
          const SizedBox(height: 24),
          _textField(
            label: 'Registration number',
            field: 'registration_number',
            controller: _registration,
            maxLength: 20,
          ),
          _textField(
            label: 'Make',
            field: 'make',
            controller: _make,
            maxLength: 50,
          ),
          _textField(
            label: 'Model',
            field: 'model',
            controller: _model,
            maxLength: 50,
          ),
          _textField(
            label: 'Year',
            field: 'year',
            controller: _year,
            maxLength: 4,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            validator: (value) {
              final year = int.tryParse(value ?? '');
              return year == null || year < 1900 || year > 2100
                  ? 'Enter a year between 1900 and 2100.'
                  : null;
            },
          ),
          _dropdown(
            'Vehicle type',
            'vehicle_type',
            _type,
            VehicleModel.vehicleTypes,
            (value) => _type = value,
          ),
          _dropdown(
            'Fuel type',
            'fuel_type',
            _fuel,
            VehicleModel.fuelTypes,
            (value) => _fuel = value,
          ),
          if (_error != null) ...[
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                key: const Key('vehicle_form_error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
            const SizedBox(height: 16),
          ],
          if (_saving) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 12),
            const Text('Saving vehicle…'),
            const SizedBox(height: 16),
          ],
          FilledButton(
            key: const Key('vehicle_save_button'),
            onPressed: _saving || _blocked ? null : () => unawaited(_save()),
            child: const Text('Save vehicle'),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            key: const Key('vehicle_cancel_button'),
            onPressed: _saving
                ? null
                : () {
                    if (!_current) {
                      return;
                    }

                    if (_blocked) {
                      widget.onRefreshRequested();
                    } else {
                      widget.onCancel();
                    }
                  },
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
              padding: const EdgeInsets.all(14),
            ),
            child: Text(_blocked ? 'Close and refresh vehicles' : 'Cancel'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _registration.dispose();
    _make.dispose();
    _model.dispose();
    _year.dispose();
    super.dispose();
  }
}
