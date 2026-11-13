from django.db import migrations

# Frozen reference data for questionnaire version 1.
# Do not import the live questionnaire, engine or application models:
# historical migrations must remain reproducible after those files change.
CANONICAL_REFERENCES = (
    (
        "starting_battery",
        "Starting and battery",
        (
            ("low_voltage_starting", "Low-voltage starting system"),
            ("starter_circuit", "Starter circuit"),
            ("electrified_readiness", "Electrified readiness system"),
        ),
    ),
    (
        "tyres_wheels",
        "Tyres and wheels",
        (
            ("tyre_damage", "Tyre damage"),
            ("tyre_pressure_assessment", "Tyre pressure assessment"),
        ),
    ),
    (
        "cooling_overheating",
        "Cooling and overheating",
        (("cooling_system", "Cooling system"),),
    ),
    (
        "brakes_steering",
        "Brakes and steering",
        (
            ("braking_system", "Braking system"),
            ("steering_system", "Steering system"),
        ),
    ),
    (
        "engine_running",
        "Engine warnings and stalling",
        (
            ("engine_management", "Engine management"),
            ("stalling_running_fault", "Stalling or running fault"),
            ("serious_system_warning", "Serious system warning"),
        ),
    ),
    (
        "fuel_electrical",
        "Fuel and electrical",
        (
            ("fuel_contamination", "Fuel contamination"),
            ("fuel_supply", "Fuel supply"),
            ("charging_system", "Charging system"),
            ("ev_energy_readiness", "EV energy or readiness"),
            ("fire_risk", "Fire risk"),
            ("high_voltage_safety", "High-voltage safety"),
            ("fuel_leak", "Fuel leak"),
            ("serious_system_warning", "Serious system warning"),
        ),
    ),
)

CATEGORY_DESCRIPTION = "Canonical category for version 1 structured roadside guidance."

FAULT_DESCRIPTION = (
    "Reference area for preliminary rule-based guidance; "
    "not a confirmed mechanical diagnosis."
)


def _ensure_reference(
    records,
    *,
    scope,
    code,
    name,
    description,
):
    """
    Create a missing reference or reuse a compatible coded reference.

    Never assign a code to a name-only record, rename an existing record,
    change its description, or change its activation state.
    """
    scoped_records = records.filter(**scope)
    existing = scoped_records.filter(code=code).first()

    # A matching name is not permission to adopt an uncoded record.
    # Case-insensitive detection also catches confusing name variants.
    name_conflicts = scoped_records.filter(name__iexact=name)

    if existing is not None:
        name_conflicts = name_conflicts.exclude(pk=existing.pk)

    if name_conflicts.exists():
        raise RuntimeError(
            f"Canonical reference conflict for "
            f"{records.model._meta.label} code {code!r}: "
            "the proposed name is already used by another record. "
            "Review the records; this migration will not map or overwrite them."
        )

    if existing is not None:
        if existing.name != name:
            raise RuntimeError(
                f"Canonical reference conflict for "
                f"{records.model._meta.label} code {code!r}: "
                "the existing coded record has a different name. "
                "Review the mapping before proceeding."
            )

        # Preserve existing descriptions and activation decisions.
        return existing

    return records.create(
        **scope,
        code=code,
        name=name,
        description=description,
        is_active=False,
    )


def create_canonical_references(apps, schema_editor):
    IssueCategory = apps.get_model("diagnostics", "IssueCategory")
    FaultArea = apps.get_model("diagnostics", "FaultArea")

    database_alias = schema_editor.connection.alias
    categories = IssueCategory.objects.using(database_alias)
    fault_areas = FaultArea.objects.using(database_alias)

    allowed_pairs = {
        (category_code, fault_code)
        for category_code, _, faults in CANONICAL_REFERENCES
        for fault_code, _ in faults
    }
    known_fault_codes = sorted({fault_code for _, fault_code in allowed_pairs})

    # Detect catalogue codes already assigned under an unexpected category.
    # The shared serious_system_warning code is explicitly allowed in both
    # engine_running and fuel_electrical.
    existing_locations = (
        fault_areas.filter(code__in=known_fault_codes)
        .order_by("pk")
        .values_list("issue_category__code", "code")
    )

    for category_code, fault_code in existing_locations:
        if (category_code, fault_code) not in allowed_pairs:
            raise RuntimeError(
                f"Canonical fault-area conflict for code {fault_code!r}: "
                "it is assigned under an unexpected or unmapped category. "
                "Review the relationship; this migration will not move it."
            )

    for category_code, category_name, faults in CANONICAL_REFERENCES:
        category = _ensure_reference(
            categories,
            scope={},
            code=category_code,
            name=category_name,
            description=CATEGORY_DESCRIPTION,
        )

        for fault_code, fault_name in faults:
            _ensure_reference(
                fault_areas,
                scope={"issue_category_id": category.pk},
                code=fault_code,
                name=fault_name,
                description=FAULT_DESCRIPTION,
            )


class Migration(migrations.Migration):
    atomic = True

    dependencies = [
        ("diagnostics", "0002_diagnostic_submission_preparation"),
    ]

    operations = [
        migrations.RunPython(
            code=create_canonical_references,
            reverse_code=migrations.RunPython.noop,
        ),
    ]
