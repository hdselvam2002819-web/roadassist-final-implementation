import 'package:flutter/material.dart';

import '../../services/driver_location_service.dart';
import 'breakdown_location_picker.dart';
import '../../widgets/breakdown_location_panel.dart';
import '../../widgets/request_essentials_card.dart';

/// Reviewed local form data. This is NOT a saved IssueReport or ServiceRequest.
/// D4D will attach a trusted IssueReport ID and create the assistance request.
class AssistanceDetailsDraft {
  const AssistanceDetailsDraft({
    required this.vehicleId,
    required this.categoryCode,
    required this.location,
    required this.assistanceType,
    required this.problemDescription,
    required this.breakdownAddress,
    required this.driverNotes,
  });

  final int vehicleId;
  final String categoryCode;
  final BreakdownLocationSelection location;
  final String assistanceType; // assessment | recovery
  final String problemDescription; // used by the skip-report path in D4D
  final String breakdownAddress; // driver-entered landmark / road details
  final String driverNotes;
}

enum _AssistanceStep { location, details, review, confirmed }

/// Standalone D4C.5 form; it never saves reports or sends an assistance POST.
/// Parent owns the accepted session scope, request workflow, and Back routing.
class AssistanceDetailsScreen extends StatefulWidget {
  const AssistanceDetailsScreen({
    required this.vehicleId,
    required this.categoryCode,
    required this.vehicleLabel,
    required this.categoryLabel,
    required this.locationService,
    required this.isSessionCurrent,
    required this.onBackToChoice,
    required this.onDetailsConfirmed,
    this.requireProblemDescription = true,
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
  final bool Function() isSessionCurrent;
  final VoidCallback onBackToChoice;
  final ValueChanged<AssistanceDetailsDraft> onDetailsConfirmed;
  final bool requireProblemDescription;
  final String initialProblemDescription;
  final bool visible;
  // Only for isolated widget tests; production renders real OpenStreetMap tiles.
  final Widget? tileLayerOverride;

  @override
  State<AssistanceDetailsScreen> createState() =>
      AssistanceDetailsScreenState();
}

class AssistanceDetailsScreenState extends State<AssistanceDetailsScreen> {
  late final TextEditingController _problem;
  final _address = TextEditingController();
  final _notes = TextEditingController();

  _AssistanceStep _step = _AssistanceStep.location;
  BreakdownLocationSelection? _location;
  static const String _assistanceType = 'assessment';
  String? _validationMessage;
  bool _acknowledged = false;
  bool _completed = false;

  bool get _current => mounted && widget.visible && widget.isSessionCurrent();

  @override
  void initState() {
    super.initState();
    _problem = TextEditingController(text: widget.initialProblemDescription);
  }

  @override
  void didUpdateWidget(covariant AssistanceDetailsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Back from the final Send screen is permitted only before its first
    // network attempt. Restore the existing form for editing without losing
    // its pin, address, notes, or selected assistance type.
    if (!oldWidget.visible && widget.visible && _completed) {
      _completed = false;
      _acknowledged = false;
      _step = _AssistanceStep.review;
    }
  }

  /// Android Back is delegated here by the owning diagnostic screen.
  void handleBack() => _back();

  @override
  void dispose() {
    _problem.dispose();
    _address.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _locationConfirmed(BreakdownLocationSelection selection) {
    if (!_current || _completed) return;
    setState(() {
      _location = selection;
      _validationMessage = null;
      _acknowledged = false;
      _step = _AssistanceStep.details;
    });
  }

  void _back() {
    if (!_current || _completed) return;
    FocusScope.of(context).unfocus();
    switch (_step) {
      case _AssistanceStep.location:
        widget.onBackToChoice();
      case _AssistanceStep.details:
        setState(() {
          _step = _AssistanceStep.location;
          _validationMessage = null;
          _acknowledged = false;
        });
      case _AssistanceStep.review:
        setState(() {
          _step = _AssistanceStep.details;
          _acknowledged = false;
        });
      case _AssistanceStep.confirmed:
        break;
    }
  }

  void _review() {
    if (!_current || _completed || _location == null) return;
    final description = _problem.text.trim();
    final address = _address.text.trim();
    final notes = _notes.text.trim();
    final placeLabel = _location!.selectedPlaceLabel;
    String? error;
    if (widget.vehicleId <= 0 || widget.categoryCode.trim().isEmpty) {
      error = 'The selected vehicle or problem is unavailable. Go back.';
    } else if (widget.requireProblemDescription && description.isEmpty) {
      error = 'Describe what happened before requesting assistance.';
    } else if (description.length > 4000) {
      error = 'Problem description must be 4000 characters or fewer.';
    } else if (placeLabel != null &&
        (placeLabel.runes.length > 500 ||
            RegExp(r'[\x00-\x1F\x7F-\x9F\u2028\u2029]').hasMatch(placeLabel))) {
      error =
          'The selected place name cannot be used. Choose another result '
          'or select the pin manually.';
    } else if (address.isEmpty) {
      error = 'Enter a road, landmark, or nearby location for the provider.';
    } else if (address.length > 500) {
      error = 'Location details must be 500 characters or fewer.';
    } else if (notes.length > 4000) {
      error = 'Additional notes must be 4000 characters or fewer.';
    }
    setState(() {
      _validationMessage = error;
      if (error == null) {
        _acknowledged = false;
        _step = _AssistanceStep.review;
      }
    });
  }

  void _confirm() {
    if (!_current ||
        _completed ||
        !_acknowledged ||
        _step != _AssistanceStep.review ||
        _location == null) {
      return;
    }
    // Lock BEFORE invoking the callback to prevent duplicate confirmation.
    final draft = AssistanceDetailsDraft(
      vehicleId: widget.vehicleId,
      categoryCode: widget.categoryCode,
      location: _location!,
      assistanceType: _assistanceType,
      problemDescription: _problem.text.trim(),
      breakdownAddress: _address.text.trim(),
      driverNotes: _notes.text.trim(),
    );
    setState(() {
      _completed = true;
      _step = _AssistanceStep.confirmed;
    });
    if (_current) widget.onDetailsConfirmed(draft);
  }

  Widget _summary(BuildContext context) {
    return Card(
      key: const Key('assistance_selected_context'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Selected vehicle',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 4),
            Text(widget.vehicleLabel),
            const SizedBox(height: 12),
            Text(
              'Problem category',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 4),
            Text(widget.categoryLabel),
          ],
        ),
      ),
    );
  }

  Widget _locationSummary({bool allowEdit = false}) {
    final selected = _location;
    if (selected == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BreakdownLocationPanel(
          location: selected.displayLabel,
          locationKey: selected.selectedPlaceLabel != null
              ? const Key('assistance_selected_place_label')
              : const Key('assistance_selected_location_description'),
        ),
        if (selected.needsExtraReview)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'This is a manually placed or approximate pin. '
              'Make sure it identifies where the vehicle is stopped.',
              key: Key('assistance_location_accuracy_warning'),
            ),
          ),
        if (allowEdit)
          TextButton.icon(
            key: const Key('assistance_edit_location'),
            onPressed: !_current || _completed
                ? null
                : () => setState(() {
                    _acknowledged = false;
                    _step = _AssistanceStep.location;
                  }),
            icon: const Icon(Icons.edit_location_alt_outlined),
            label: const Text('Change pin'),
          ),
      ],
    );
  }

  Widget _details() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _locationSummary(allowEdit: true),
        const SizedBox(height: 18),
        Text(
          'Assistance details',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 6),
        Text(
          'Roadside assistance / assessment',
          key: const Key('assistance_type_fixed'),
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 8),
        const Text(
          'A garage can assess your vehicle. Repairs are not guaranteed; '
          'towing is not booked through RoadAssist.',
          key: Key('assistance_type_description'),
        ),
        const SizedBox(height: 16),
        TextField(
          key: const Key('assistance_problem_description'),
          controller: _problem,
          enabled: _current,
          maxLength: 4000,
          minLines: 2,
          maxLines: 4,
          decoration: InputDecoration(
            labelText: widget.requireProblemDescription
                ? 'What happened? (required)'
                : 'Additional problem description (optional)',
            hintText: 'Describe only what you have already noticed.',
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('assistance_breakdown_address'),
          controller: _address,
          enabled: _current,
          maxLength: 500,
          minLines: 2,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Landmark or address (required)',
            hintText: 'e.g. near the main gate or bus stop',

            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('assistance_driver_notes'),
          controller: _notes,
          enabled: _current,
          maxLength: 4000,
          minLines: 2,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Extra notes (optional)',
            border: OutlineInputBorder(),
          ),
        ),
        if (_validationMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _validationMessage!,
              key: const Key('assistance_form_error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        FilledButton(
          key: const Key('assistance_review_button'),
          onPressed: _current ? _review : null,
          child: const Text('Review details'),
        ),
      ],
    );
  }

  Widget _reviewField(String label, String value) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label: ',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          TextSpan(text: value),
        ],
      ),
    );
  }

  Widget _reviewContent() {
    final description = _problem.text.trim();
    final address = _address.text.trim();
    final notes = _notes.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Review your details',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 12),
        _locationSummary(allowEdit: true),
        const SizedBox(height: 12),
        RequestEssentialsCard(
          items: [
            const RequestEssentialItem(
              label: 'Assistance',
              value: 'Roadside assessment',
              icon: Icons.build_outlined,
            ),
            if (description.isNotEmpty)
              RequestEssentialItem(
                label: 'Problem',
                value: description,
                icon: Icons.report_problem_outlined,
              ),
            RequestEssentialItem(
              label: 'Landmark',
              value: address,
              icon: Icons.place_outlined,
            ),
          ],
        ),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: 8),
          _reviewField('Notes', notes),
        ],
        const SizedBox(height: 12),
        TextButton.icon(
          key: const Key('assistance_edit_details'),
          onPressed: _current
              ? () => setState(() {
                  _acknowledged = false;
                  _step = _AssistanceStep.details;
                })
              : null,
          icon: const Icon(Icons.edit_outlined),
          label: const Text('Edit details'),
        ),
        const SizedBox(height: 8),
        CheckboxListTile(
          key: const Key('assistance_location_acknowledgement'),
          contentPadding: EdgeInsets.zero,
          value: _acknowledged,
          onChanged: _current
              ? (checked) => setState(() => _acknowledged = checked == true)
              : null,
          title: const Text('I have checked the breakdown pin and details.'),
          subtitle: const Text(
            'The pin must show where the vehicle is stopped. '
            'No assistance request has been sent yet.',
          ),
          controlAffinity: ListTileControlAffinity.leading,
        ),
        const SizedBox(height: 8),
        FilledButton(
          key: const Key('assistance_confirm_details'),
          onPressed: _current && _acknowledged ? _confirm : null,
          child: const Text('Continue to send'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isSessionCurrent()) return const SizedBox.shrink();
    return Column(
      key: const Key('assistance_details_screen'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            IconButton(
              key: const Key('assistance_back_button'),
              onPressed: _current && !_completed ? _back : null,
              tooltip: 'Go back',
              icon: const BackButtonIcon(),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Request assistance',
                style: Theme.of(context).textTheme.headlineMedium,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _summary(context),
        const SizedBox(height: 14),
        Container(
          key: const Key('assistance_safety_notice'),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFFFFF2DA),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE5B45E), width: 1.3),
          ),
          child: const Text.rich(
            TextSpan(
              style: TextStyle(color: Color(0xFF493920)),
              children: [
                TextSpan(
                  text: 'Safety first: ',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                TextSpan(
                  text:
                      'Stay away from traffic and hazardous vehicle parts. '
                      'If there is immediate danger, contact emergency services. '
                      'This form does not establish that the vehicle is safe to drive.',
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
        switch (_step) {
          _AssistanceStep.location => BreakdownLocationPicker(
            key: const Key('assistance_embedded_location_picker'),
            locationService: widget.locationService,
            isSessionCurrent: widget.isSessionCurrent,
            visible: widget.visible,
            onConfirmed: _locationConfirmed,
            initialSelection: _location,
            tileLayerOverride: widget.tileLayerOverride,
          ),
          _AssistanceStep.details => _details(),
          _AssistanceStep.review => _reviewContent(),
          _AssistanceStep.confirmed => const Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Icon(Icons.check_circle_outline, size: 36),
              SizedBox(height: 8),
              Text(
                'Details confirmed.',
                key: Key('assistance_details_confirmed'),
              ),
              SizedBox(height: 8),
              Text(
                'This only prepares the request. '
                'No assistance request has been sent yet.',
              ),
            ],
          ),
        },
      ],
    );
  }
}
