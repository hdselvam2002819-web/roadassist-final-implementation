from django.core.exceptions import ValidationError
from django.db import models


class AssistanceType(models.TextChoices):
    ASSESSMENT = "assessment", "Assessment"
    RECOVERY = "recovery", "Recovery / towing"


URGENCY_RANK = {
    "low": 0,
    "medium": 1,
    "high": 2,
    "emergency": 3,
}


def _invalid_context():
    raise ValidationError(
        {
            "issue_report_id": (
                "The saved diagnostic context cannot be verified safely. "
                "Refresh the report; do not create a duplicate assistance request."
            ),
        }
    )


def _reference_matches(reference, record):
    if record is None:
        return reference is None

    return (
        isinstance(reference, dict)
        and type(reference.get("id")) is int
        and reference["id"] == record.pk
        and reference.get("code") == record.code
    )


def reject_known_specialist_hazards(snapshot):
    """
    Recognize recorded hazards only. Never infer them from free text.

    This also protects older requests that already have a structured
    snapshot, without requiring every legacy record to have that schema.
    """
    if not isinstance(snapshot, dict):
        return

    decisions = []
    primary = snapshot.get("primary_decision")
    if isinstance(primary, dict):
        decisions.append(primary)

    warnings = snapshot.get("triggered_safety_decisions")
    if isinstance(warnings, list):
        decisions.extend(item for item in warnings if isinstance(item, dict))

    dangerous_faults = {
        "fire_risk",
        "high_voltage_safety",
        "fuel_leak",
    }

    if any(
        decision.get("code") in ("S01", "S02")
        or decision.get("fault_area_code")
        in ("fire_risk", "high_voltage_safety", "fuel_leak")
        for decision in decisions
    ):
        raise ValidationError(
            {
                "issue_report_id": (
                    "RoadAssist cannot verify the specialist emergency response "
                    "required for this incident. Ordinary roadside matching is "
                    "unavailable. If there is immediate danger, contact local "
                    "emergency services."
                ),
            }
        )


def structured_report_context(report):
    """
    Interpret the accepted snapshot, not current questionnaire rules.

    Different triggered warnings may legitimately have different
    categories, faults and severity levels.
    """
    snapshot = report.diagnostic_snapshot

    if (
        report.submission_id is None
        or report.submission_fingerprint is None
        or not isinstance(snapshot, dict)
        or snapshot.get("snapshot_schema_version") != 1
        or snapshot.get("request_format_version") != 1
        or snapshot.get("submission_id") != str(report.submission_id)
    ):
        _invalid_context()

    requirements = snapshot.get("assistance_requirements")
    primary = snapshot.get("primary_decision")
    references = snapshot.get("accepted_references")
    warnings = snapshot.get("triggered_safety_decisions")

    if (
        not isinstance(requirements, dict)
        or not isinstance(primary, dict)
        or not isinstance(references, dict)
        or not isinstance(warnings, list)
        or not all(isinstance(item, dict) for item in warnings)
    ):
        _invalid_context()

    vehicle = references.get("vehicle")
    minimum = requirements.get("minimum_urgency")
    fault = report.possible_fault_area
    fault_code = fault.code if fault is not None else None

    if (
        not isinstance(vehicle, dict)
        or type(vehicle.get("id")) is not int
        or vehicle["id"] != report.vehicle_id
        or not isinstance(minimum, str)
        or minimum not in URGENCY_RANK
        or not isinstance(vehicle.get("vehicle_type"), str)
        or not isinstance(vehicle.get("fuel_type"), str)
        or not report.issue_category.code
        or not _reference_matches(
            references.get("effective_category"), report.issue_category
        )
        or not _reference_matches(references.get("possible_fault_area"), fault)
        or (fault is not None and fault.issue_category_id != report.issue_category_id)
    ):
        _invalid_context()

    expected_values = (
        (snapshot.get("severity_level"), minimum),
        (primary.get("severity_level"), minimum),
        (report.severity_level, minimum),
        (
            snapshot.get("effective_category_code"),
            report.issue_category.code,
        ),
        (primary.get("category_code"), report.issue_category.code),
        (
            requirements.get("issue_category_code"),
            report.issue_category.code,
        ),
        (primary.get("fault_area_code"), fault_code),
        (requirements.get("fault_area_code"), fault_code),
        (
            snapshot.get("vehicle_type_at_evaluation"),
            vehicle["vehicle_type"],
        ),
        (
            snapshot.get("fuel_type_at_evaluation"),
            vehicle["fuel_type"],
        ),
        (requirements.get("vehicle_type"), vehicle["vehicle_type"]),
        (requirements.get("fuel_type"), vehicle["fuel_type"]),
    )

    if any(actual != expected for actual, expected in expected_values):
        _invalid_context()

    # Validate warning severities, but do not require their categories
    # or faults to equal the primary decision.
    for warning in warnings:
        severity = warning.get("severity_level")
        if (
            not isinstance(severity, str)
            or severity not in URGENCY_RANK
            or URGENCY_RANK[severity] > URGENCY_RANK[minimum]
        ):
            _invalid_context()

    reject_known_specialist_hazards(snapshot)

    return {
        "legacy": False,
        "vehicle_type": vehicle["vehicle_type"],
        "fuel_type": vehicle["fuel_type"],
        "minimum_urgency": minimum,
    }


def new_request_context(report):
    context = structured_report_context(report)

    # Creation-time checks only. Do not repeat these at offer acceptance.
    if (
        context["vehicle_type"] != report.vehicle.vehicle_type
        or context["fuel_type"] != report.vehicle.fuel_type
    ):
        raise ValidationError(
            {
                "issue_report_id": (
                    "Vehicle technical details changed after troubleshooting. "
                    "Repeat troubleshooting before creating a new request."
                ),
            }
        )

    return context


def request_matching_context(service_request):
    report = service_request.issue_report

    if (
        service_request.driver_id != report.driver_id
        or service_request.vehicle_id != report.vehicle_id
        or service_request.vehicle.driver_id != service_request.driver_id
        or service_request.issue_category_id != report.issue_category_id
    ):
        _invalid_context()

    if service_request.assistance_type is None:
        # Compatibility path: no new fuel/service declarations are invented.
        # Do not reject an old offer merely because its vehicle is archived.
        reject_known_specialist_hazards(report.diagnostic_snapshot)

        snapshot = report.diagnostic_snapshot
        recorded_emergency = report.severity_level == "emergency" or (
            isinstance(snapshot, dict) and snapshot.get("severity_level") == "emergency"
        )

        return {
            "legacy": True,
            "vehicle_type": service_request.vehicle.vehicle_type,
            "fuel_type": service_request.vehicle.fuel_type,
            "assistance_type": None,
            "emergency": (
                service_request.urgency_level == "emergency" or recorded_emergency
            ),
        }

    if service_request.assistance_type not in AssistanceType.values:
        _invalid_context()

    context = structured_report_context(report)
    urgency = service_request.urgency_level

    if (
        service_request.possible_fault_area_id != report.possible_fault_area_id
        or not isinstance(urgency, str)
        or urgency not in URGENCY_RANK
        or URGENCY_RANK[urgency] < URGENCY_RANK[context["minimum_urgency"]]
    ):
        _invalid_context()

    return {
        **context,
        "assistance_type": service_request.assistance_type,
        "emergency": urgency == "emergency",
    }
