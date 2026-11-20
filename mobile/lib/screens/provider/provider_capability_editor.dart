import 'package:flutter/material.dart';

import '../../services/provider_workflow_service.dart';

/// Values from a deliberate operator submission, not assumed manufacturer
/// certifications. One create submission produces one capability per category.
class ProviderCapabilityDraft {
  const ProviderCapabilityDraft({
    required this.categoryIds,
    required this.vehicleType,
    required this.supportedMakes,
    required this.supportsAllMakes,
    required this.fuelTypes,
    required this.notes,
  });

  final List<int> categoryIds;
  final String vehicleType;
  final List<String> supportedMakes;
  final bool supportsAllMakes;
  final List<String> fuelTypes;
  final String notes;
}

/// Session-scoped dialog; the ProviderHomeScreen owns its navigation route.
/// Reuse the same form for multi-category creation and single-row editing.
class ProviderCapabilityEditor extends StatefulWidget {
  const ProviderCapabilityEditor({
    required this.categories,
    required this.options,
    this.existing,
    super.key,
  });

  final List<ProviderCategory> categories;
  final ProviderCapabilityOptions options;
  final ProviderCapabilityInfo? existing;

  @override
  State<ProviderCapabilityEditor> createState() =>
      _ProviderCapabilityEditorState();
}

class _ProviderCapabilityEditorState extends State<ProviderCapabilityEditor> {
  late String _vehicleType;
  late final Set<int> _categories;
  late final Set<String> _makes;
  late final Set<String> _fuels;
  late final TextEditingController _notes;
  String _search = '';
  bool _allMakes = false;

  bool get _editing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _vehicleType =
        existing?.vehicleType ?? widget.options.vehicleTypes.first.value;
    _categories = existing == null ? <int>{} : <int>{existing.categoryId};
    _makes = existing == null ? <String>{} : existing.supportedMakes.toSet();
    _fuels = existing == null ? <String>{} : existing.fuelTypes.toSet();
    _allMakes = existing?.supportsAllMakes ?? false;
    _notes = TextEditingController(text: existing?.notes ?? '');
  }

  @override
  void dispose() {
    _notes.dispose();
    super.dispose();
  }

  bool get _valid =>
      _categories.isNotEmpty &&
      _fuels.isNotEmpty &&
      (_allMakes || _makes.isNotEmpty) &&
      _notes.text.trim().length <= 2000;

  void _submit() {
    if (!_valid) return;
    Navigator.of(context).pop(
      ProviderCapabilityDraft(
        categoryIds: _categories.toList()..sort(),
        vehicleType: _vehicleType,
        supportedMakes: _allMakes ? <String>[] : (_makes.toList()..sort()),
        supportsAllMakes: _allMakes,
        fuelTypes: _fuels.toList()..sort(),
        notes: _notes.text.trim(),
      ),
    );
  }

  Widget _heading(String title) => Padding(
    padding: const EdgeInsets.only(bottom: 8, top: 16),
    child: Text(
      title,
      style: Theme.of(context).textTheme.titleSmall
          ?.copyWith(fontWeight: FontWeight.w700),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final options = widget.options;
    final filteredMakes = options.makes
        .where((item) {
          final value = _search.trim().toLowerCase();
          return value.isEmpty ||
              item.label.toLowerCase().contains(value) ||
              item.value.toLowerCase().contains(value);
        })
        .toList(growable: false);

    return AlertDialog(
      key: const Key('provider_capability_editor_dialog'),
      scrollable: true,
      title: Text(
        _editing ? 'Edit garage capability' : 'Declare garage capabilities',
      ),
      content: SizedBox(
        width: 500,
        // Account for the on-screen keyboard so Save stays reachable.
        height:
            ((MediaQuery.sizeOf(context).height -
                        MediaQuery.viewInsetsOf(context).bottom) *
                    0.52)
                .clamp(160.0, 430.0)
                .toDouble(),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Declare only vehicles and issues your garage can genuinely '
                'assess. The same selected makes and fuels apply to every '
                'selected issue category.',
              ),
              _heading('Vehicle type'),
              DropdownButtonFormField<String>(
                key: const Key('provider_capability_vehicle_type'),
                initialValue: _vehicleType,
                isExpanded: true,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: 'Select vehicle type',
                ),
                items: [
                  for (final item in options.vehicleTypes)
                    DropdownMenuItem(
                      value: item.value,
                      child: Text(item.label),
                    ),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _vehicleType = value);
                },
              ),
              _heading('Supported vehicle makes'),
              CheckboxListTile(
                key: const Key('provider_capability_all_makes'),
                contentPadding: EdgeInsets.zero,
                title: const Text('All recognized makes'),
                subtitle: const Text(
                  'Choose only if your garage can genuinely assess every '
                  'manufacturer listed below.',
                ),
                value: _allMakes,
                onChanged: (checked) => setState(() {
                  _allMakes = checked == true;
                  if (_allMakes) _makes.clear();
                }),
              ),
              if (!_allMakes) ...[
                TextField(
                  key: const Key('provider_capability_brand_search'),
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                    hintText: 'Search makes (e.g. Toyota)',
                  ),
                  onChanged: (value) => setState(() => _search = value),
                ),
                const SizedBox(height: 6),
                Text('${_makes.length} make(s) selected'),
                SizedBox(
                  height: 174,
                  child: filteredMakes.isEmpty
                      ? const Center(child: Text('No matching makes'))
                      : ListView.builder(
                          key: const Key('provider_capability_brand_choices'),
                          itemCount: filteredMakes.length,
                          itemBuilder: (context, index) {
                            final item = filteredMakes[index];
                            return CheckboxListTile(
                              key: Key(
                                'provider_capability_make_${item.value}',
                              ),
                              dense: true,
                              title: Text(item.label),
                              value: _makes.contains(item.value),
                              onChanged: (checked) => setState(() {
                                if (checked == true) {
                                  _makes.add(item.value);
                                } else {
                                  _makes.remove(item.value);
                                }
                              }),
                            );
                          },
                        ),
                ),
                if (_makes.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final make in options.makes.where(
                          (item) => _makes.contains(item.value),
                        ))
                          InputChip(
                            label: Text(make.label),
                            onDeleted: () =>
                                setState(() => _makes.remove(make.value)),
                          ),
                      ],
                    ),
                  ),
              ],
              _heading(_editing ? 'Issue category' : 'Issue categories'),
              if (_editing && widget.existing!.faultAreaName != null)
                const Text(
                  'This declaration has a specific fault scope. Its issue '
                  'category is locked to avoid accidentally broadening support.',
                ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final category in widget.categories)
                    FilterChip(
                      key: Key('provider_capability_category_${category.id}'),
                      label: Text(category.name),
                      selected: _categories.contains(category.id),
                      onSelected:
                          _editing && widget.existing!.faultAreaName != null
                          ? null
                          : (selected) => setState(() {
                              if (_editing) {
                                _categories
                                  ..clear()
                                  ..add(category.id);
                              } else if (selected) {
                                _categories.add(category.id);
                              } else {
                                _categories.remove(category.id);
                              }
                            }),
                    ),
                ],
              ),
              _heading('Supported fuel types'),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final fuel in options.fuelTypes)
                    FilterChip(
                      key: Key('provider_capability_fuel_${fuel.value}'),
                      label: Text(fuel.label),
                      selected: _fuels.contains(fuel.value),
                      onSelected: (selected) => setState(() {
                        if (selected) {
                          _fuels.add(fuel.value);
                        } else {
                          _fuels.remove(fuel.value);
                        }
                      }),
                    ),
                ],
              ),
              _heading('Additional notes (optional)'),
              TextField(
                key: const Key('provider_capability_notes'),
                controller: _notes,
                minLines: 2,
                maxLines: 3,
                maxLength: 2000,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  hintText: 'Equipment or service limitations',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              Text(
                _editing
                    ? 'Changes can affect matching and availability. Garage '
                          'approval stays the same; active jobs are unaffected.'
                    : 'Selected categories share these makes and fuels. '
                          'Create separate entries if coverage differs.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          key: const Key('provider_capability_save_button'),
          onPressed: _valid ? _submit : null,
          icon: const Icon(Icons.save_outlined),
          label: Text(_editing ? 'Save changes' : 'Save capabilities'),
        ),
      ],
    );
  }
}
