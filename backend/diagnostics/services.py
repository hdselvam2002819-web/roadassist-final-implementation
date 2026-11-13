import hashlib
import json
import re
import sqlite3
from copy import deepcopy
from dataclasses import dataclass
from hmac import compare_digest

from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import (
    DatabaseError,
    IntegrityError,
    connection,
    transaction,
)

from vehicles.models import Vehicle

from .models import (
    FaultArea,
    IssueCategory,
    IssueReport,
    TroubleshootingRule,
)
from .questionnaire import (
    CATEGORY_LABELS,
    INTRODUCTION,
    QuestionnaireInputError,
    build_questionnaire,
)
from .rule_engine import evaluate_questionnaire


def normalize_text(value):
    value = value or ""
    value = value.lower()
    value = re.sub(r"\s+", " ", value)
    return value.strip()


def extract_keywords(rule):
    return [
        normalize_text(keyword)
        for keyword in rule.symptom_keywords.split(",")
        if normalize_text(keyword)
    ]


def count_keyword_matches(rule, combined_text):
    keywords = extract_keywords(rule)

    if not keywords:
        return 0

    return sum(1 for keyword in keywords if keyword in combined_text)


def select_best_rule(rules, combined_text):
    scored_rules = []

    for rule in rules:
        keyword_score = count_keyword_matches(
            rule,
            combined_text,
        )

        if keyword_score > 0:
            scored_rules.append((rule, keyword_score))

    if not scored_rules:
        return None

    scored_rules.sort(
        key=lambda result: (
            -result[1],
            result[0].priority,
            result[0].id,
        )
    )

    return scored_rules[0][0]


def find_troubleshooting_rule(
    issue_category,
    possible_fault_area,
    description,
    symptoms,
):
    """
    Select one deterministic rule using category, fault area,
    keyword matches, priority, and database ID.

    This returns preliminary rule-based guidance, not a confirmed
    mechanical diagnosis.
    """
    combined_text = normalize_text(f"{description} {symptoms}")

    rules = TroubleshootingRule.objects.filter(
        is_active=True,
        issue_category=issue_category,
    ).select_related(
        "issue_category",
        "fault_area",
    )

    if possible_fault_area is not None:
        exact_rules = rules.filter(fault_area=possible_fault_area)

        exact_match = select_best_rule(
            exact_rules,
            combined_text,
        )

        if exact_match is not None:
            return exact_match

        general_rules = rules.filter(fault_area__isnull=True)

        return select_best_rule(
            general_rules,
            combined_text,
        )

    general_rules = rules.filter(fault_area__isnull=True)

    return select_best_rule(
        general_rules,
        combined_text,
    )


STRUCTURED_REQUEST_FORMAT_VERSION = 1


DIAGNOSTIC_SAFETY_NOTICE = INTRODUCTION


class DiagnosticServiceError(Exception):
    """Safe error contract for the future structured API views."""

    def __init__(
        self,
        code,
        detail,
        *,
        status_code=400,
        preliminary_guidance=None,
    ):
        self.code = code
        self.detail = detail
        self.status_code = status_code
        self.preliminary_guidance = deepcopy(preliminary_guidance)

        # Do not put request content or database exception text in str(error).
        super().__init__(code)

    def as_response_data(self):
        return {
            "code": self.code,
            "detail": deepcopy(self.detail),
            "persistence_confirmed": False,
            "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
            "preliminary_guidance": deepcopy(self.preliminary_guidance),
        }


@dataclass(frozen=True)
class StructuredSubmissionResult:
    report: IssueReport
    created: bool

    @property
    def replayed(self):
        return not self.created


def _require_driver(driver):
    if (
        not getattr(driver, "is_authenticated", False)
        or getattr(driver, "pk", None) is None
        or not getattr(driver, "is_active", False)
        or getattr(driver, "role", None) != "driver"
    ):
        raise DiagnosticServiceError(
            "driver_required",
            "Authenticated Driver access is required.",
            status_code=403,
        )


def _owned_active_vehicle(driver, vehicle_id, *, for_update=False):
    queryset = Vehicle.objects.all()

    if for_update:
        queryset = queryset.select_for_update()

    try:
        return queryset.get(
            pk=vehicle_id,
            driver_id=driver.pk,
            is_active=True,
        )
    except Vehicle.DoesNotExist:
        raise DiagnosticServiceError(
            "vehicle_unavailable",
            "The selected vehicle is unavailable.",
            status_code=404,
        ) from None


def _canonical_category(
    category_code,
    *,
    selected=False,
    for_update=False,
):
    if category_code not in CATEGORY_LABELS:
        raise DiagnosticServiceError(
            "unsupported_category" if selected else "reference_unavailable",
            (
                "Unsupported diagnostic category."
                if selected
                else "Diagnostic reference data is unavailable."
            ),
            status_code=400 if selected else 503,
        )

    queryset = IssueCategory.objects.all()

    if for_update:
        queryset = queryset.select_for_update()

    try:
        return queryset.get(code=category_code, is_active=True)
    except IssueCategory.DoesNotExist:
        raise DiagnosticServiceError(
            "category_unavailable" if selected else "reference_unavailable",
            (
                "The selected diagnostic category is unavailable."
                if selected
                else "Diagnostic reference data is unavailable."
            ),
            status_code=404 if selected else 503,
        ) from None


def _effective_fault_area(category, fault_code):
    if fault_code is None:
        return None

    try:
        return FaultArea.objects.select_for_update().get(
            issue_category_id=category.pk,
            code=fault_code,
            is_active=True,
        )
    except FaultArea.DoesNotExist:
        raise DiagnosticServiceError(
            "reference_unavailable",
            "Diagnostic reference data is unavailable.",
            status_code=503,
        ) from None


def _database_failure(error, preliminary_guidance=None):
    native_code = getattr(error.__cause__, "sqlite_errorcode", None)
    sqlite_busy = (
        connection.vendor == "sqlite"
        and isinstance(native_code, int)
        and (native_code & 0xFF) in {sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED}
    )

    return DiagnosticServiceError(
        "diagnostics_busy" if sqlite_busy else "diagnostics_storage_error",
        (
            "The diagnostic operation could not be confirmed. "
            "Please try again when the service is available."
        ),
        status_code=503 if sqlite_busy else 500,
        preliminary_guidance=preliminary_guidance,
    )


def _is_submission_unique_violation(error):
    cause = error.__cause__

    if connection.vendor == "sqlite":
        # IssueReport's only non-primary-key UNIQUE constraint is currently
        # unique_submission_per_driver. Do not classify other constraint
        # failures or inspect error-message strings.
        return (
            getattr(cause, "sqlite_errorcode", None) == sqlite3.SQLITE_CONSTRAINT_UNIQUE
        )

    # Exact constraint identification where the driver provides it.
    diagnostic = getattr(cause, "diag", None)
    return (
        getattr(diagnostic, "constraint_name", None) == "unique_submission_per_driver"
    )


def get_structured_categories(*, driver):
    _require_driver(driver)

    try:
        return list(
            IssueCategory.objects.filter(
                is_active=True,
                code__in=tuple(CATEGORY_LABELS),
            ).order_by("name", "id")
        )
    except DatabaseError as error:
        raise _database_failure(error) from None


def get_structured_questionnaire(*, driver, vehicle_id, category_code):
    _require_driver(driver)

    try:
        vehicle = _owned_active_vehicle(driver, vehicle_id)
        category = _canonical_category(category_code, selected=True)

        questionnaire = build_questionnaire(
            category_code=category.code,
            vehicle_type=vehicle.vehicle_type,
            fuel_type=vehicle.fuel_type,
        )

        return {
            **questionnaire,
            "vehicle_id": vehicle.pk,
            "issue_category_id": category.pk,
            "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
        }
    except QuestionnaireInputError as error:
        raise DiagnosticServiceError(
            "invalid_questionnaire",
            error.errors,
            status_code=error.status_code,
        ) from None
    except DatabaseError as error:
        raise _database_failure(error) from None


def _submission_fingerprint(validated_data):
    """
    Frozen API-v1 canonicalization.

    Do not add current database state, results or the submission UUID.
    Changing this format requires an explicit compatibility strategy.
    """
    payload = {
        "request_format_version": STRUCTURED_REQUEST_FORMAT_VERSION,
        "vehicle_id": validated_data["vehicle_id"],
        "category_code": validated_data["category_code"],
        "questionnaire_version": validated_data["questionnaire_version"],
        "answers": validated_data["answers"],
        "description": validated_data["description"],
        "symptoms": validated_data.get("symptoms", ""),
    }

    encoded = json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
        allow_nan=False,
    ).encode("utf-8")

    return hashlib.sha256(encoded).hexdigest()


def _existing_submission_result(driver, submission_id, fingerprint):
    report = IssueReport.objects.filter(
        driver_id=driver.pk, submission_id=submission_id
    ).first()

    if report is None:
        return None

    stored_fingerprint = report.submission_fingerprint

    if (
        not isinstance(stored_fingerprint, str)
        or re.fullmatch(r"[0-9a-f]{64}", stored_fingerprint) is None
    ):
        raise DiagnosticServiceError(
            "saved_submission_unavailable",
            "The saved submission cannot be replayed safely.",
            status_code=503,
        )

    if not compare_digest(stored_fingerprint, fingerprint):
        raise DiagnosticServiceError(
            "submission_conflict",
            "This submission ID was already used with different information.",
            status_code=409,
        )

    snapshot = report.diagnostic_snapshot

    if (
        not isinstance(snapshot, dict)
        or snapshot.get("snapshot_schema_version") != 1
        or snapshot.get("request_format_version") != STRUCTURED_REQUEST_FORMAT_VERSION
        or snapshot.get("submission_id") != str(submission_id)
    ):
        raise DiagnosticServiceError(
            "saved_submission_unavailable",
            "The saved submission cannot be replayed safely.",
            status_code=503,
        )

    return StructuredSubmissionResult(report=report, created=False)


def _reference_snapshot(record):
    if record is None:
        return None

    return {
        "id": record.pk,
        "code": record.code,
        "name": record.name,
    }


def _preliminary_guidance(snapshot):
    # Safe computed guidance only: no submitted text, fingerprint,
    # raw exceptions or internal database details.
    return {
        key: deepcopy(snapshot[key])
        for key in (
            "troubleshooting_result",
            "recommended_action",
            "safety_warning",
            "severity_level",
            "requires_assistance",
            "driving_safety_confirmed",
        )
    }


def submit_structured_diagnostics(*, driver, validated_data):
    """
    Accept StructuredTroubleshootRequestSerializer.validated_data.

    One insert attempt; no automatic request or mutation retries.
    Must be called outside an application-owned atomic transaction.
    """
    _require_driver(driver)

    submission_id = validated_data["submission_id"]
    fingerprint = _submission_fingerprint(validated_data)
    preliminary_guidance = None

    try:
        try:
            # Replay before current version, activation or vehicle checks.
            existing = _existing_submission_result(
                driver,
                submission_id,
                fingerprint,
            )
            if existing is not None:
                return existing

            # A successful new result is returned only after this outermost
            # transaction has exited successfully.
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

                    assessment = evaluate_questionnaire(
                        questionnaire_version=validated_data["questionnaire_version"],
                        category_code=validated_data["category_code"],
                        vehicle_type=vehicle.vehicle_type,
                        fuel_type=vehicle.fuel_type,
                        answers=validated_data["answers"],
                    )

                    snapshot = assessment.to_snapshot()
                    preliminary_guidance = _preliminary_guidance(snapshot)

                    # Compute guidance before reference resolution so a
                    # reference/persistence failure need not hide an
                    # already-established emergency warning.
                    selected_category = _canonical_category(
                        validated_data["category_code"],
                        selected=True,
                        for_update=True,
                    )

                    if assessment.primary.category_code == selected_category.code:
                        effective_category = selected_category
                    else:
                        effective_category = _canonical_category(
                            assessment.primary.category_code,
                            for_update=True,
                        )

                    fault_area = _effective_fault_area(
                        effective_category,
                        assessment.primary.fault_area_code,
                    )

                    snapshot.update(
                        {
                            "snapshot_schema_version": 1,
                            "request_format_version": (
                                STRUCTURED_REQUEST_FORMAT_VERSION
                            ),
                            "submission_id": str(submission_id),
                            "description": validated_data["description"],
                            "symptoms": validated_data.get("symptoms", ""),
                            "accepted_references": {
                                "selected_category": _reference_snapshot(
                                    selected_category
                                ),
                                "effective_category": _reference_snapshot(
                                    effective_category
                                ),
                                "possible_fault_area": _reference_snapshot(fault_area),
                                "vehicle": {
                                    "id": vehicle.pk,
                                    "registration_number": (
                                        vehicle.registration_number
                                    ),
                                    "make": vehicle.make,
                                    "model": vehicle.model,
                                    "year": vehicle.year,
                                    "vehicle_type": vehicle.vehicle_type,
                                    "fuel_type": vehicle.fuel_type,
                                },
                            },
                        }
                    )

                    report = IssueReport(
                        driver=driver,
                        vehicle=vehicle,
                        issue_category=effective_category,
                        possible_fault_area=fault_area,
                        matched_rule=None,
                        submission_id=submission_id,
                        submission_fingerprint=fingerprint,
                        diagnostic_snapshot=snapshot,
                        description=validated_data["description"],
                        symptoms=validated_data.get("symptoms", ""),
                        troubleshooting_result=snapshot["troubleshooting_result"],
                        recommended_action=snapshot["recommended_action"],
                        safety_warning=snapshot["safety_warning"],
                        severity_level=snapshot["severity_level"],
                        troubleshooting_status=(
                            IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN
                        ),
                        is_resolved=False,
                        assistance_requested=False,
                    )

                    # Preserve field, relationship and model validation.
                    # Leave the current sole IssueReport constraint
                    # (Driver/submission uniqueness) to the database so a
                    # concurrent submission is not misreported as HTTP 400.
                    report.full_clean(validate_constraints=False)
                    report.save(force_insert=True)

                    result = StructuredSubmissionResult(
                        report=report,
                        created=True,
                    )

            return result

        except IntegrityError as error:
            # The atomic block has already rolled back before this lookup.
            if not _is_submission_unique_violation(error):
                raise

            existing = _existing_submission_result(
                driver,
                submission_id,
                fingerprint,
            )

            if existing is None:
                # Do not invent a successful replay without a saved row.
                raise

            return existing

    except QuestionnaireInputError as error:
        raise DiagnosticServiceError(
            "invalid_questionnaire",
            error.errors,
            status_code=error.status_code,
        ) from None

    except DjangoValidationError:
        raise DiagnosticServiceError(
            "diagnostic_report_invalid",
            "The diagnostic report could not be validated safely.",
            status_code=503,
            preliminary_guidance=preliminary_guidance,
        ) from None

    except DiagnosticServiceError as error:
        if error.preliminary_guidance is None:
            error.preliminary_guidance = deepcopy(preliminary_guidance)
        raise

    except DatabaseError as error:
        # Includes failures during transaction exit/commit. Never return
        # created=True after a database failure.
        raise _database_failure(
            error,
            preliminary_guidance,
        ) from None


def update_structured_report_outcome(*, report_id, driver, outcome):
    """
    Update mutable workflow flags only. Never rewrite a diagnostic snapshot.
    Legacy reports continue through the unchanged serializer branch.
    """
    from service_requests.models import ServiceRequest

    _require_driver(driver)

    allowed_outcomes = {
        IssueReport.TroubleshootingStatus.RESOLVED,
        IssueReport.TroubleshootingStatus.UNRESOLVED,
        IssueReport.TroubleshootingStatus.SKIPPED,
    }

    if outcome not in allowed_outcomes:
        raise DiagnosticServiceError(
            "invalid_outcome",
            {"outcome": ["Use resolved, unresolved or skipped."]},
        )

    try:
        with transaction.atomic():
            try:
                report = IssueReport.objects.select_for_update().get(
                    pk=report_id, driver_id=driver.pk
                )
            except IssueReport.DoesNotExist:
                raise DiagnosticServiceError(
                    "report_unavailable",
                    "The selected report is unavailable.",
                    status_code=404,
                ) from None

            snapshot = report.diagnostic_snapshot
            if not isinstance(snapshot, dict) or not snapshot:
                raise DiagnosticServiceError(
                    "saved_diagnostics_unavailable",
                    "The saved diagnostics cannot be updated safely.",
                    status_code=503,
                )

            resolved = outcome == IssueReport.TroubleshootingStatus.RESOLVED

            # Repeating the current outcome is a harmless no-op.
            unchanged = (
                report.troubleshooting_status == outcome
                and report.is_resolved == resolved
            )

            if not unchanged:
                assistance_exists = report.service_requests.exclude(
                    status=ServiceRequest.Status.CANCELLED
                ).exists()

                if assistance_exists:
                    raise DiagnosticServiceError(
                        "outcome_conflict",
                        (
                            "The troubleshooting outcome cannot be changed "
                            "after a non-cancelled assistance request exists."
                        ),
                        status_code=409,
                    )

                report.troubleshooting_status = outcome
                report.is_resolved = resolved
                report.save(
                    update_fields=[
                        "troubleshooting_status",
                        "is_resolved",
                        "updated_at",
                    ]
                )

        return report

    except DatabaseError as error:
        raise _database_failure(error) from None
