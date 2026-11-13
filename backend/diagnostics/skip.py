"""A separate, idempotent report path for drivers who skip troubleshooting.

A skipped report is not an assurance of vehicle safety and never itself
creates a roadside ServiceRequest.
"""

import hashlib
import json
from collections.abc import Mapping

from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import DatabaseError, IntegrityError, transaction
from rest_framework import serializers

from .models import IssueReport, SeverityLevel
from .services import (
    DiagnosticServiceError,
    StructuredSubmissionResult,
    _canonical_category,
    _database_failure,
    _existing_submission_result,
    _is_submission_unique_violation,
    _owned_active_vehicle,
    _reference_snapshot,
    _require_driver,
)


class _StrictSkipUUIDField(serializers.UUIDField):
    def to_internal_value(self, data):
        if not isinstance(data, str):
            self.fail("invalid")
        return super().to_internal_value(data)


class _StrictSkipVehicleField(serializers.IntegerField):
    def to_internal_value(self, data):
        if type(data) is not int:
            self.fail("invalid")
        return super().to_internal_value(data)


class _StrictSkipTextField(serializers.CharField):
    def to_internal_value(self, data):
        if not isinstance(data, str):
            self.fail("invalid")
        if any(0xD800 <= ord(character) <= 0xDFFF for character in data):
            raise serializers.ValidationError("Invalid text encoding.")
        return super().to_internal_value(data)


class SkipTroubleshootingRequestSerializer(serializers.Serializer):
    """No answers, fault codes, urgency, or safety claims are accepted."""

    submission_id = _StrictSkipUUIDField()
    vehicle_id = _StrictSkipVehicleField(min_value=1, max_value=9223372036854775807)
    category_code = _StrictSkipTextField(max_length=64, trim_whitespace=False)
    description = _StrictSkipTextField(max_length=4000, trim_whitespace=True)

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError(
                {
                    "non_field_errors": ["Supply a JSON object."],
                }
            )
        if any(field not in self.fields for field in data):
            raise serializers.ValidationError(
                {
                    "non_field_errors": ["Unexpected fields are not accepted."],
                }
            )
        return super().to_internal_value(data)


def _skip_fingerprint(values):
    payload = {
        "workflow": "skip_troubleshooting_v1",
        "request_format_version": 1,
        "vehicle_id": values["vehicle_id"],
        "category_code": values["category_code"],
        "description": values["description"],
    }
    encoded = json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
        allow_nan=False,
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _skip_snapshot(values, vehicle, category):
    outcome = (
        "Troubleshooting was skipped at the Driver's request. "
        "No possible mechanical fault has been identified."
    )
    action = (
        "Request a qualified general assessment or appropriate recovery. "
        "Describe the observations to the Provider so they can assess "
        "equipment and suitability before accepting."
    )
    warning = (
        "Safety questions were not completed. RoadAssist has not "
        "confirmed that the vehicle is safe to drive. Do not drive "
        "or test the vehicle to investigate the problem. If there is "
        "fire, suspected fuel leakage, dangerous electrical damage, "
        "or immediate danger, do not use ordinary roadside matching; "
        "contact local emergency services."
    )
    return {
        "snapshot_schema_version": 1,
        "request_format_version": 1,
        "submission_id": str(values["submission_id"]),
        "troubleshooting_mode": "skipped",
        "safety_screening_performed": False,
        "questionnaire_version": None,
        "answers": None,
        "questions": [],
        "description": values["description"],
        "symptoms": "",
        "reported_category_code": category.code,
        "effective_category_code": category.code,
        "category_reclassified": False,
        "vehicle_type_at_evaluation": vehicle.vehicle_type,
        "fuel_type_at_evaluation": vehicle.fuel_type,
        "primary_decision": {
            "code": "SKIPPED",
            "category_code": category.code,
            "fault_area_code": None,
            "severity_level": SeverityLevel.HIGH,
            "outcome": outcome,
            "guidance": action,
        },
        "triggered_safety_decisions": [],
        "troubleshooting_result": outcome,
        "recommended_action": action,
        "safety_warning": warning,
        "severity_level": SeverityLevel.HIGH,
        "requires_assistance": True,
        "driving_safety_confirmed": False,
        "assistance_requirements": {
            "issue_category_code": category.code,
            "fault_area_code": None,
            "minimum_urgency": SeverityLevel.HIGH,
            "vehicle_type": vehicle.vehicle_type,
            "fuel_type": vehicle.fuel_type,
            "requires_general_assessment": True,
            "eligibility_enforcement_pending": True,
        },
        "accepted_references": {
            "selected_category": _reference_snapshot(category),
            "effective_category": _reference_snapshot(category),
            "possible_fault_area": None,
            "vehicle": {
                "id": vehicle.pk,
                "registration_number": vehicle.registration_number,
                "make": vehicle.make,
                "model": vehicle.model,
                "year": vehicle.year,
                "vehicle_type": vehicle.vehicle_type,
                "fuel_type": vehicle.fuel_type,
            },
        },
    }


def submit_skipped_troubleshooting(*, driver, validated_data):
    """Save once, replay exactly; never create a ServiceRequest here."""
    _require_driver(driver)
    submission_id = validated_data["submission_id"]
    fingerprint = _skip_fingerprint(validated_data)
    try:
        try:
            existing = _existing_submission_result(
                driver,
                submission_id,
                fingerprint,
            )
            if existing is not None:
                return existing

            with transaction.atomic(durable=True):
                result = _existing_submission_result(
                    driver,
                    submission_id,
                    fingerprint,
                )
                if result is None:
                    vehicle = _owned_active_vehicle(
                        driver,
                        validated_data["vehicle_id"],
                        for_update=True,
                    )
                    category = _canonical_category(
                        validated_data["category_code"],
                        selected=True,
                        for_update=True,
                    )
                    snapshot = _skip_snapshot(validated_data, vehicle, category)
                    report = IssueReport(
                        driver=driver,
                        vehicle=vehicle,
                        issue_category=category,
                        possible_fault_area=None,
                        matched_rule=None,
                        submission_id=submission_id,
                        submission_fingerprint=fingerprint,
                        diagnostic_snapshot=snapshot,
                        description=validated_data["description"],
                        symptoms="",
                        troubleshooting_result=snapshot["troubleshooting_result"],
                        recommended_action=snapshot["recommended_action"],
                        safety_warning=snapshot["safety_warning"],
                        severity_level=SeverityLevel.HIGH,
                        troubleshooting_status=(
                            IssueReport.TroubleshootingStatus.SKIPPED
                        ),
                        is_resolved=False,
                        assistance_requested=False,
                    )
                    report.full_clean(validate_constraints=False)
                    report.save(force_insert=True)
                    result = StructuredSubmissionResult(report=report, created=True)

            return result
        except IntegrityError as error:
            if not _is_submission_unique_violation(error):
                raise
            existing = _existing_submission_result(
                driver,
                submission_id,
                fingerprint,
            )
            if existing is None:
                raise
            return existing
    except DjangoValidationError:
        raise DiagnosticServiceError(
            "skipped_report_invalid",
            "The report could not be validated safely.",
            status_code=503,
        ) from None
    except DatabaseError as error:
        raise _database_failure(error) from None
