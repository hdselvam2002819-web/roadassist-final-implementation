from decimal import Decimal, InvalidOperation

from django.conf import settings
from django.contrib.auth import get_user_model
from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import IntegrityError, transaction
from django.db.models import F
from django.utils import timezone

from diagnostics.models import IssueReport
from matching.models import ProviderMatch
from matching.services import (
    append_provider_matches,
    evaluate_declared_capability,
    generate_provider_matches,
)

from matching.offer_policy import (
    matching_state,
    offer_deadline,
    offer_is_actionable,
)
from providers.models import ProviderCapability
from .models import RequestStatusHistory, ServiceRequest
from .safety import (
    AssistanceType,
    URGENCY_RANK,
    new_request_context,
    request_matching_context,
)

User = get_user_model()

ACTIVE_BLOCKING_STATUSES = (
    ServiceRequest.Status.REQUESTED,
    ServiceRequest.Status.MATCHED,
    ServiceRequest.Status.ACCEPTED,
    ServiceRequest.Status.ON_THE_WAY,
    ServiceRequest.Status.ARRIVED,
    ServiceRequest.Status.IN_PROGRESS,
    ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
)

VALID_PROVIDER_TRANSITIONS = {
    ServiceRequest.Status.ACCEPTED: ServiceRequest.Status.ON_THE_WAY,
    ServiceRequest.Status.ON_THE_WAY: ServiceRequest.Status.ARRIVED,
    ServiceRequest.Status.ARRIVED: ServiceRequest.Status.IN_PROGRESS,
    ServiceRequest.Status.IN_PROGRESS: ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
}


class ServiceWorkflowError(Exception):
    def __init__(self, detail):
        self.detail = detail
        super().__init__(str(detail))


class ServiceWorkflowConflict(ServiceWorkflowError):
    pass


class ServiceWorkflowNotFound(ServiceWorkflowError):
    pass


def run_model_validation(instance):
    try:
        instance.full_clean()
    except DjangoValidationError as error:
        if hasattr(error, "message_dict"):
            detail = error.message_dict
        else:
            detail = {"detail": error.messages}
        raise ServiceWorkflowError(detail) from None


def record_status_change(service_request, status, changed_by, note=""):
    return RequestStatusHistory.objects.create(
        service_request=service_request,
        status=status,
        changed_by=changed_by,
        note=note,
    )


def get_blocking_request(driver, *, exclude_request_id=None):
    """Active work or any *unsettled* completed job blocks new assistance.

    Missing financial records remain blocked; only a verified Stripe test
    settlement or an explicitly recorded zero-charge settlement is exempt.
    """

    requests = ServiceRequest.objects.filter(driver=driver)

    if exclude_request_id is not None:
        requests = requests.exclude(pk=exclude_request_id)

    completed_request = (
        requests.filter(status=ServiceRequest.Status.COMPLETED)
        .exclude(payment_record__status__in=("paid", "no_charge"))
        .order_by("-requested_at")
        .first()
    )

    if completed_request is not None:
        return completed_request

    return (
        requests.filter(status__in=ACTIVE_BLOCKING_STATUSES)
        .order_by("-requested_at")
        .first()
    )


def driver_has_blocking_request(driver):
    return get_blocking_request(driver) is not None


@transaction.atomic
def create_service_request_and_match(driver, validated_data):
    User.objects.select_for_update().get(pk=driver.pk)
    issue_report_id = validated_data["issue_report_id"]

    try:
        issue_report = (
            # Lock the issue report itself, not nullable related fault areas.
            # PostgreSQL rejects FOR UPDATE on a nullable outer join.
            IssueReport.objects.select_for_update(of=("self",))
            .select_related("vehicle", "issue_category", "possible_fault_area")
            .get(pk=issue_report_id, driver=driver)
        )
    except IssueReport.DoesNotExist:
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "The selected IssueReport is unavailable or does not "
                    "belong to the authenticated Driver."
                ),
            }
        ) from None

    if issue_report.vehicle.driver_id != driver.id:
        raise ServiceWorkflowError(
            {
                "issue_report_id": "The IssueReport vehicle does not belong to the authenticated Driver."
            }
        )
    if not issue_report.vehicle.is_active:
        raise ServiceWorkflowError(
            {
                "issue_report_id": "Roadside assistance cannot be requested for an inactive vehicle."
            }
        )
    if (
        issue_report.is_resolved
        or issue_report.troubleshooting_status
        == IssueReport.TroubleshootingStatus.RESOLVED
    ):
        raise ServiceWorkflowError(
            {
                "issue_report_id": "A resolved IssueReport cannot be used to request roadside assistance."
            }
        )

    allowed_report_statuses = (
        IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN,
        IssueReport.TroubleshootingStatus.UNRESOLVED,
        IssueReport.TroubleshootingStatus.SKIPPED,
    )
    if issue_report.troubleshooting_status not in allowed_report_statuses:
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "Complete, skip, or mark troubleshooting as "
                    "unresolved before requesting assistance."
                ),
            }
        )

    duplicate_request_exists = (
        ServiceRequest.objects.filter(issue_report=issue_report)
        .exclude(status=ServiceRequest.Status.CANCELLED)
        .exists()
    )
    if duplicate_request_exists:
        raise ServiceWorkflowError(
            {
                "issue_report_id": "A non-cancelled roadside service request already exists for this IssueReport."
            }
        )

    blocking_request = get_blocking_request(driver)
    if blocking_request is not None:
        if blocking_request.status == ServiceRequest.Status.COMPLETED:
            raise ServiceWorkflowError(
                {
                    "detail": "Complete payment for your previous roadside service before requesting another service."
                }
            )
        raise ServiceWorkflowError(
            {"detail": "You already have an active roadside service request."}
        )

    requested_urgency = validated_data.get("urgency_level", "medium")
    requested_assistance_type = validated_data.get(
        "assistance_type", AssistanceType.ASSESSMENT
    )
    if not isinstance(requested_urgency, str) or requested_urgency not in URGENCY_RANK:
        raise ServiceWorkflowError({"urgency_level": "Enter a valid urgency level."})
    if requested_assistance_type not in AssistanceType.values:
        raise ServiceWorkflowError(
            {"assistance_type": "Select assessment or recovery."}
        )

    has_structured_metadata = (
        issue_report.submission_id is not None
        or issue_report.submission_fingerprint is not None
        or issue_report.diagnostic_snapshot not in (None, {})
    )
    if has_structured_metadata:
        try:
            context = new_request_context(issue_report)
        except DjangoValidationError as error:
            raise ServiceWorkflowConflict(error.message_dict) from None
        assistance_type = requested_assistance_type
        effective_urgency = max(
            requested_urgency,
            context["minimum_urgency"],
            key=URGENCY_RANK.__getitem__,
        )
    else:
        if issue_report.issue_category.code is not None or (
            issue_report.possible_fault_area is not None
            and issue_report.possible_fault_area.code is not None
        ):
            raise ServiceWorkflowConflict(
                {
                    "issue_report_id": "The structured diagnostic metadata is incomplete. Repeat structured troubleshooting."
                }
            )
        if not settings.ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED:
            raise ServiceWorkflowConflict(
                {
                    "issue_report_id": "Create a structured diagnostic report before requesting new roadside assistance."
                }
            )
        if requested_assistance_type != AssistanceType.ASSESSMENT:
            raise ServiceWorkflowConflict(
                {
                    "assistance_type": "An explicit recovery request requires a structured diagnostic report."
                }
            )
        assistance_type = None
        effective_urgency = (
            "emergency"
            if issue_report.severity_level == "emergency"
            else requested_urgency
        )

    service_request = ServiceRequest(
        issue_report=issue_report,
        driver=driver,
        vehicle=issue_report.vehicle,
        issue_category=issue_report.issue_category,
        possible_fault_area=issue_report.possible_fault_area,
        accepted_provider=None,
        breakdown_address=validated_data.get("breakdown_address", ""),
        breakdown_place_label=validated_data.get("breakdown_place_label"),
        breakdown_latitude=validated_data["breakdown_latitude"],
        breakdown_longitude=validated_data["breakdown_longitude"],
        status=ServiceRequest.Status.REQUESTED,
        urgency_level=effective_urgency,
        assistance_type=assistance_type,
        driver_notes=validated_data.get("driver_notes", ""),
        last_matching_attempt_at=timezone.now(),
    )
    run_model_validation(service_request)
    service_request.save()
    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.REQUESTED,
        changed_by=driver,
        note="Roadside assistance requested by the Driver.",
    )

    issue_report.assistance_requested = True
    issue_report_update_fields = ["assistance_requested", "updated_at"]
    if (
        issue_report.troubleshooting_status
        == IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN
    ):
        issue_report.troubleshooting_status = (
            IssueReport.TroubleshootingStatus.UNRESOLVED
        )
        issue_report.is_resolved = False
        issue_report_update_fields.extend(["troubleshooting_status", "is_resolved"])
    run_model_validation(issue_report)
    issue_report.save(update_fields=issue_report_update_fields)

    try:
        provider_matches = generate_provider_matches(service_request)
    except DjangoValidationError as error:
        if hasattr(error, "message_dict"):
            detail = error.message_dict
        else:
            detail = {"detail": error.messages}
        raise ServiceWorkflowError(detail) from None

    if provider_matches:
        service_request.status = ServiceRequest.Status.MATCHED
        service_request.save(update_fields=["status", "updated_at"])
        record_status_change(
            service_request=service_request,
            status=ServiceRequest.Status.MATCHED,
            changed_by=driver,
            note="Suitable Provider matches were generated.",
        )

    return service_request, len(provider_matches)


def _validated_service_charge(value, field_name):
    if not isinstance(value, (str, Decimal)):
        raise ServiceWorkflowError({field_name: "Supply an exact decimal amount."})
    try:
        amount = Decimal(value)
    except (InvalidOperation, ValueError, TypeError):
        raise ServiceWorkflowError({field_name: "Enter a valid LKR amount."}) from None

    if (
        not amount.is_finite()
        or amount < Decimal("0.00")
        or amount > Decimal("99999999.99")
    ):
        raise ServiceWorkflowError(
            {field_name: "Enter an amount from 0.00 to 99999999.99 LKR."}
        )
    rounded = amount.quantize(Decimal("0.01"))
    if amount != rounded:
        raise ServiceWorkflowError({field_name: "Use no more than two decimal places."})
    return rounded


def _locked_provider_offer(match_id, provider_user):
    """Called inside a transaction. Request-first lock order; SQLite is not row-locking."""
    request_id = (
        ProviderMatch.objects.filter(pk=match_id, provider_profile__user=provider_user)
        .values_list("service_request_id", flat=True)
        .first()
    )
    if request_id is None:
        raise ServiceWorkflowNotFound("The Provider match was not found.")
    try:
        service_request = ServiceRequest.objects.select_for_update().get(pk=request_id)
        provider_match = (
            ProviderMatch.objects.select_for_update()
            .select_related("provider_profile")
            .get(
                pk=match_id,
                service_request_id=request_id,
                provider_profile__user=provider_user,
            )
        )
    except (ServiceRequest.DoesNotExist, ProviderMatch.DoesNotExist):
        raise ServiceWorkflowNotFound("The Provider match was not found.") from None
    return provider_match, service_request


@transaction.atomic
def retry_provider_matching(
    service_request_id,
    driver,
    expected_revision,
):
    try:
        request = (
            # Keep the request's row lock without locking nullable
            # select_related() joins (supported by PostgreSQL and SQLite).
            ServiceRequest.objects.select_for_update(of=("self",))
            .select_related(
                "driver",
                "vehicle",
                "issue_report",
                "issue_report__vehicle",
                "issue_report__issue_category",
                "issue_report__possible_fault_area",
                "issue_category",
                "possible_fault_area",
            )
            .get(
                pk=service_request_id,
                driver=driver,
            )
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The service request was not found.") from None

    if (
        type(expected_revision) is not int
        or expected_revision < 1
        or expected_revision != request.matching_revision
    ):
        raise ServiceWorkflowConflict(
            "The provider-search state changed. " "Refresh this request."
        )

    now = timezone.now()

    if not matching_state(request, now=now)["can_retry"]:
        raise ServiceWorkflowConflict(
            "Another search is unavailable now. "
            "Refresh the request to review its "
            "provider-search status."
        )

    claimed = ServiceRequest.objects.filter(
        pk=request.pk,
        driver=driver,
        matching_revision=expected_revision,
        accepted_provider__isnull=True,
        status__in=(
            ServiceRequest.Status.REQUESTED,
            ServiceRequest.Status.MATCHED,
        ),
    ).update(
        matching_revision=F("matching_revision") + 1,
        last_matching_attempt_at=now,
        status=ServiceRequest.Status.REQUESTED,
        updated_at=now,
    )

    if claimed != 1:
        raise ServiceWorkflowConflict(
            "The request changed before another " "search could start."
        )

    expired_count = 0
    closed_count = 0

    pending = list(
        ProviderMatch.objects.filter(
            service_request=request,
            response_status=ProviderMatch.ResponseStatus.PENDING,
        ).select_related("service_request")
    )

    for offer in pending:
        deadline = offer_deadline(offer)

        expired = deadline is not None and deadline <= now

        changed = ProviderMatch.objects.filter(
            pk=offer.pk,
            response_status=ProviderMatch.ResponseStatus.PENDING,
        ).update(
            response_status=(
                ProviderMatch.ResponseStatus.EXPIRED
                if expired
                else ProviderMatch.ResponseStatus.CLOSED
            ),
            responded_at=deadline if expired else now,
        )

        if changed != 1:
            raise ServiceWorkflowConflict(
                "An offer changed while the new " "search was starting."
            )

        expired_count += int(expired)
        closed_count += int(not expired)

    request.matching_revision = expected_revision + 1
    request.last_matching_attempt_at = now
    request.status = ServiceRequest.Status.REQUESTED
    request.updated_at = now

    try:
        matches = append_provider_matches(
            request,
            now=now,
        )
    except (DjangoValidationError, IntegrityError):
        raise ServiceWorkflowConflict(
            "The provider search could not be " "recorded safely. Refresh it."
        ) from None

    record_status_change(
        request,
        ServiceRequest.Status.REQUESTED,
        driver,
        note=(
            f"Provider search round "
            f"{request.matching_revision} started. "
            f"{expired_count} offer(s) expired; "
            f"{closed_count} unavailable offer(s) closed. "
            "Each Provider may receive at most "
            "two offers for this request."
        ),
    )

    if matches:
        request.status = ServiceRequest.Status.MATCHED

        request.save(
            update_fields=[
                "status",
                "updated_at",
            ]
        )

        record_status_change(
            request,
            ServiceRequest.Status.MATCHED,
            driver,
            note="Suitable Provider matches were generated.",
        )

    return request, len(matches)


@transaction.atomic
def accept_provider_match(match_id, provider_user):
    provider_match, service_request = _locked_provider_offer(match_id, provider_user)
    if provider_match.response_status != ProviderMatch.ResponseStatus.PENDING:
        raise ServiceWorkflowConflict("This Provider match is no longer pending.")
    if service_request.accepted_provider_id is not None:
        raise ServiceWorkflowConflict(
            "Another Provider has already accepted this request."
        )
    if service_request.status != ServiceRequest.Status.MATCHED:
        raise ServiceWorkflowConflict(
            "This service request is no longer available for acceptance."
        )

    provider_profile = provider_match.provider_profile
    if not provider_profile.is_active:
        raise ServiceWorkflowError("The Provider profile is inactive.")
    if not provider_profile.is_verified:
        raise ServiceWorkflowError("The Provider profile is not verified.")
    if not provider_profile.is_available:
        raise ServiceWorkflowError("The Provider is not currently available.")

    try:
        capability = (
            ProviderCapability.objects.select_for_update()
            .select_related("provider_profile", "provider_profile__user")
            .get(
                pk=provider_match.matched_capability_id,
                provider_profile_id=provider_profile.pk,
            )
        )
    except ProviderCapability.DoesNotExist:
        raise ServiceWorkflowConflict(
            "The matched capability is no longer available."
        ) from None

    try:
        context = request_matching_context(service_request)
    except DjangoValidationError as error:
        raise ServiceWorkflowConflict(error.message_dict) from None

    if evaluate_declared_capability(service_request, capability, context) is None:
        raise ServiceWorkflowConflict(
            "The Provider no longer satisfies this offer’s capability scope."
        )
    provider_match.matched_capability = capability
    provider_match.service_request = service_request

    response_time = timezone.now()

    if not offer_is_actionable(
        provider_match,
        now=response_time,
    ):
        raise ServiceWorkflowConflict(
            "This offer expired or belongs "
            "to an earlier search."
        )

    service_request.accepted_provider = provider_profile
    service_request.status = ServiceRequest.Status.ACCEPTED
    service_request.accepted_at = response_time
    run_model_validation(service_request)
    claimed = ServiceRequest.objects.filter(
        pk=service_request.pk,
        status=ServiceRequest.Status.MATCHED,
        accepted_provider__isnull=True,
        matching_revision=service_request.matching_revision,
    ).update(
        accepted_provider=provider_profile,
        status=ServiceRequest.Status.ACCEPTED,
        accepted_at=response_time,
        updated_at=response_time,
    )
    if claimed != 1:
        raise ServiceWorkflowConflict(
            "This request changed before acceptance was confirmed."
        )

    provider_match.response_status = ProviderMatch.ResponseStatus.ACCEPTED
    provider_match.responded_at = response_time
    run_model_validation(provider_match)
    responded = ProviderMatch.objects.filter(
        pk=provider_match.pk,
        response_status=ProviderMatch.ResponseStatus.PENDING,
    ).update(
        response_status=ProviderMatch.ResponseStatus.ACCEPTED,
        responded_at=response_time,
    )
    if responded != 1:
        raise ServiceWorkflowConflict("This Provider match is no longer pending.")

    ProviderMatch.objects.filter(
        service_request=service_request,
        response_status=ProviderMatch.ResponseStatus.PENDING,
    ).exclude(pk=provider_match.pk).update(
        response_status=ProviderMatch.ResponseStatus.CLOSED,
        responded_at=response_time,
    )
    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.ACCEPTED,
        changed_by=provider_user,
        note="The matched Provider accepted the request.",
    )
    return service_request, provider_match


@transaction.atomic
def reject_provider_match(match_id, provider_user):
    provider_match, service_request = _locked_provider_offer(match_id, provider_user)
    if provider_match.response_status != ProviderMatch.ResponseStatus.PENDING:
        raise ServiceWorkflowConflict("This Provider match is no longer pending.")
    if service_request.accepted_provider_id is not None:
        raise ServiceWorkflowConflict("This request has already been accepted.")
    if service_request.status != ServiceRequest.Status.MATCHED:
        raise ServiceWorkflowConflict(
            "This request is no longer available for an offer response."
        )

    response_time = timezone.now()

    deadline = offer_deadline(provider_match)

    if (
        provider_match.matching_round
        != service_request.matching_revision
        or (
            deadline is not None
            and deadline <= response_time
        )
    ):
        raise ServiceWorkflowConflict(
            "This offer expired or belongs "
            "to an earlier search."
        )

    provider_match.response_status = (
        ProviderMatch.ResponseStatus.REJECTED
    )
    provider_match.responded_at = response_time
    run_model_validation(provider_match)
    responded = ProviderMatch.objects.filter(
        pk=provider_match.pk,
        response_status=ProviderMatch.ResponseStatus.PENDING,
    ).update(
        response_status=ProviderMatch.ResponseStatus.REJECTED,
        responded_at=response_time,
    )
    if responded != 1:
        raise ServiceWorkflowConflict("This Provider match is no longer pending.")

    another_pending_match_exists = ProviderMatch.objects.filter(
        service_request=service_request,
        response_status=ProviderMatch.ResponseStatus.PENDING,
    ).exists()
    if (
        not another_pending_match_exists
        and service_request.status == ServiceRequest.Status.MATCHED
    ):
        changed = ServiceRequest.objects.filter(
            pk=service_request.pk,
            status=ServiceRequest.Status.MATCHED,
            accepted_provider__isnull=True,
        ).update(status=ServiceRequest.Status.REQUESTED, updated_at=response_time)
        if changed != 1:
            raise ServiceWorkflowConflict(
                "This request changed while the offer was being declined."
            )
        service_request.status = ServiceRequest.Status.REQUESTED
        record_status_change(
            service_request=service_request,
            status=ServiceRequest.Status.REQUESTED,
            changed_by=provider_user,
            note="All current Provider offers were declined. No automatic rematching was started.",
        )
    return service_request, provider_match


@transaction.atomic
def save_assigned_mechanic(
    service_request_id, provider_user, *, name, phone, live_location_url
):
    """One request-specific mechanic assignment; never alters status/payment."""
    try:
        request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            accepted_provider__user=provider_user,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The assigned service request was not found.") from None

    if request.status not in (
        ServiceRequest.Status.ACCEPTED,
        ServiceRequest.Status.ON_THE_WAY,
        ServiceRequest.Status.ARRIVED,
        ServiceRequest.Status.IN_PROGRESS,
    ):
        raise ServiceWorkflowConflict(
            "Mechanic details can be edited only while the job is active."
        )

    changed_at = timezone.now()
    ServiceRequest.objects.filter(pk=request.pk).update(
        assigned_mechanic_name=name,
        assigned_mechanic_phone=phone,
        assigned_mechanic_location_url=live_location_url,
        assigned_mechanic_updated_at=changed_at,
        assigned_mechanic_consent_confirmed_at=changed_at,
        updated_at=changed_at,
    )
    return request


@transaction.atomic
def transition_provider_status(
    service_request_id,
    provider_user,
    new_status,
    provider_notes=None,
    final_service_charge=None,
    work_summary=None,
):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            accepted_provider__user=provider_user,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound(
            "The assigned service request was not found."
        ) from None

    previous_status = service_request.status
    expected_status = VALID_PROVIDER_TRANSITIONS.get(previous_status)

    if expected_status != new_status:
        raise ServiceWorkflowError(
            {
                "status": (
                    f"Cannot change status from " f"{previous_status} to {new_status}."
                ),
            }
        )

    # Do not dispatch a garage job without a recorded, consented mechanic.
    # Protect this at the service layer as well as in the Flutter UI, so an
    # API client cannot bypass the check. External location-link outages after
    # dispatch do not block any later status or payment transitions.
    if new_status == ServiceRequest.Status.ON_THE_WAY and (
        not service_request.assigned_mechanic_name.strip()
        or not service_request.assigned_mechanic_phone.strip()
        or not service_request.assigned_mechanic_location_url.strip()
        or service_request.assigned_mechanic_consent_confirmed_at is None
    ):
        raise ServiceWorkflowConflict(
            {
                "assigned_mechanic": (
                    "Save the mechanic's name, phone number and consented "
                    "Google Maps live-location link before marking On the way."
                )
            }
        )

    finishing = new_status == ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION
    changes = {
        "status": new_status,
        "updated_at": timezone.now(),
    }

    if provider_notes is not None:
        if not isinstance(provider_notes, str):
            raise ServiceWorkflowError({"provider_notes": "Supply text."})
        changes["provider_notes"] = provider_notes

    if finishing:
        if final_service_charge is None:
            raise ServiceWorkflowError(
                {"final_service_charge": "Enter the final service charge."}
            )
        if not isinstance(work_summary, str):
            raise ServiceWorkflowError({"work_summary": "Describe the work completed."})

        summary = work_summary.strip()
        if not summary or len(summary) > 2000:
            raise ServiceWorkflowError(
                {
                    "work_summary": (
                        "Supply a nonblank work summary of at most " "2000 characters."
                    ),
                }
            )

        if service_request.final_service_charge is not None:
            raise ServiceWorkflowConflict(
                "A final service charge has already been recorded."
            )

        changes["final_service_charge"] = _validated_service_charge(
            final_service_charge,
            "final_service_charge",
        )
        changes["work_summary"] = summary
        changes["service_charge_revision"] = 1
        history_note = (
            "Provider marked the work as finished and recorded the "
            "final service charge. Waiting for Driver confirmation."
        )
    else:
        if final_service_charge is not None or work_summary is not None:
            raise ServiceWorkflowError(
                {
                    "detail": (
                        "Final charge and work summary are accepted only "
                        "when marking work finished."
                    ),
                }
            )
        history_note = f"Provider updated the request to {new_status}."

    changed = ServiceRequest.objects.filter(
        pk=service_request.pk,
        accepted_provider_id=service_request.accepted_provider_id,
        status=previous_status,
        final_service_charge__isnull=True,
        service_charge_revision=0,
    ).update(**changes)
    if changed != 1:
        raise ServiceWorkflowConflict(
            "The request changed before this update was confirmed."
        )

    for field, value in changes.items():
        setattr(service_request, field, value)

    record_status_change(
        service_request=service_request,
        status=new_status,
        changed_by=provider_user,
        note=history_note,
    )

    return service_request


@transaction.atomic
def correct_service_charge(
    service_request_id,
    provider_user,
    final_service_charge,
    expected_charge_revision,
    reason,
):
    if provider_user.role != User.Role.PROVIDER or not provider_user.is_active:
        raise ServiceWorkflowNotFound("The assigned service request was not found.")

    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            accepted_provider__user=provider_user,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound(
            "The assigned service request was not found."
        ) from None

    if service_request.status != ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION:
        raise ServiceWorkflowConflict(
            "Charges can be corrected only while awaiting Driver confirmation."
        )

    previous_charge = service_request.final_service_charge
    previous_revision = service_request.service_charge_revision

    if previous_charge is None or previous_revision < 1:
        raise ServiceWorkflowConflict(
            "This historical request has no recorded charge to correct."
        )

    if type(expected_charge_revision) is not int or expected_charge_revision < 1:
        raise ServiceWorkflowError(
            {"expected_charge_revision": "Supply a valid integer revision."}
        )

    if expected_charge_revision != previous_revision:
        raise ServiceWorkflowConflict(
            "The charge changed. Refresh before submitting a correction."
        )

    if previous_revision >= 2147483647:
        raise ServiceWorkflowConflict(
            "This charge cannot receive another revision through this endpoint."
        )

    amount = _validated_service_charge(
        final_service_charge,
        "final_service_charge",
    )
    if amount == previous_charge:
        raise ServiceWorkflowError(
            {"final_service_charge": "Enter a different amount to correct."}
        )

    if not isinstance(reason, str):
        raise ServiceWorkflowError({"reason": "Supply a correction reason."})

    normalized_reason = " ".join(reason.split())
    if not normalized_reason or len(normalized_reason) > 500:
        raise ServiceWorkflowError(
            {"reason": "Supply a nonblank reason of at most 500 characters."}
        )

    next_revision = previous_revision + 1
    changed_at = timezone.now()

    changed = ServiceRequest.objects.filter(
        pk=service_request.pk,
        accepted_provider_id=service_request.accepted_provider_id,
        status=ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
        final_service_charge=previous_charge,
        service_charge_revision=expected_charge_revision,
        work_summary=service_request.work_summary,
    ).update(
        final_service_charge=amount,
        service_charge_revision=next_revision,
        updated_at=changed_at,
    )

    if changed != 1:
        raise ServiceWorkflowConflict(
            "The request changed before the correction was confirmed. "
            "Refresh the job; do not automatically repeat the correction."
        )

    service_request.final_service_charge = amount
    service_request.service_charge_revision = next_revision
    service_request.updated_at = changed_at

    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
        changed_by=provider_user,
        note=(
            f"Final service charge corrected: LKR {previous_charge:.2f} "
            f"to LKR {amount:.2f}. Charge revision {next_revision}. "
            f"Reason: {normalized_reason}"
        ),
    )

    return service_request


@transaction.atomic
def confirm_driver_completion(
    service_request_id,
    driver,
    reviewed_service_charge=None,
    reviewed_service_charge_revision=None,
):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            driver=driver,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The service request was not found.") from None

    if service_request.accepted_provider_id is None:
        raise ServiceWorkflowError("This request has no accepted Provider.")

    if service_request.status != ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION:
        raise ServiceWorkflowError(
            "Completion can only be confirmed after the Provider "
            "marks the work as finished."
        )

    charge = service_request.final_service_charge
    revision = service_request.service_charge_revision

    if charge is not None:
        if reviewed_service_charge is None or reviewed_service_charge_revision is None:
            raise ServiceWorkflowError(
                {
                    "detail": (
                        "Review the latest recorded charge and revision "
                        "before confirming completion."
                    ),
                }
            )
        if (
            type(reviewed_service_charge_revision) is not int
            or reviewed_service_charge_revision < 1
        ):
            raise ServiceWorkflowError(
                {
                    "reviewed_service_charge_revision": (
                        "Supply a valid integer charge revision."
                    ),
                }
            )

        reviewed = _validated_service_charge(
            reviewed_service_charge,
            "reviewed_service_charge",
        )
        if reviewed != charge or reviewed_service_charge_revision != revision:
            raise ServiceWorkflowConflict(
                {
                    "detail": (
                        "The service charge changed or the review is stale. "
                        "Refresh and review the latest amount before confirming."
                    ),
                }
            )
    elif (
        reviewed_service_charge is not None
        or reviewed_service_charge_revision is not None
    ):
        raise ServiceWorkflowConflict(
            "This historical request has no recorded service charge."
        )

    completed_at = timezone.now()
    current = ServiceRequest.objects.filter(
        pk=service_request.pk,
        driver=driver,
        status=ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
        accepted_provider_id=service_request.accepted_provider_id,
        final_service_charge=charge,
        service_charge_revision=revision,
        work_summary=service_request.work_summary,
    )
    changed = current.update(
        status=ServiceRequest.Status.COMPLETED,
        completed_at=completed_at,
        updated_at=completed_at,
    )
    if changed != 1:
        raise ServiceWorkflowConflict(
            "The request changed before completion was confirmed."
        )

    service_request.status = ServiceRequest.Status.COMPLETED
    service_request.completed_at = completed_at
    service_request.updated_at = completed_at

    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.COMPLETED,
        changed_by=driver,
        note="Driver confirmed completion of the roadside service.",
    )

    # A Driver-confirmed, explicitly recorded zero charge is settled without Stripe.
    # Historical NULL charges are never silently treated as free.
    if charge == Decimal("0.00"):
        from payments.models import PaymentRecord

        PaymentRecord.objects.create(
            service_request=service_request,
            amount_minor=0,
            currency="LKR",
            service_charge_revision=revision,
            status=PaymentRecord.Status.NO_CHARGE,
        )

    return service_request


@transaction.atomic
def cancel_driver_request(service_request_id, driver):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            driver=driver,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The service request was not found.") from None

    cancellable_statuses = (
        ServiceRequest.Status.REQUESTED,
        ServiceRequest.Status.MATCHED,
    )
    if (
        service_request.status not in cancellable_statuses
        or service_request.accepted_provider_id is not None
    ):
        raise ServiceWorkflowError(
            "A Driver may cancel only a requested or matched service request."
        )
    cancellation_time = timezone.now()
    changed = ServiceRequest.objects.filter(
        pk=service_request.pk,
        driver=driver,
        status=service_request.status,
        status__in=cancellable_statuses,
        accepted_provider__isnull=True,
    ).update(
        status=ServiceRequest.Status.CANCELLED,
        cancelled_at=cancellation_time,
        updated_at=cancellation_time,
    )
    if changed != 1:
        raise ServiceWorkflowConflict(
            "This request changed before cancellation was confirmed."
        )
    service_request.status = ServiceRequest.Status.CANCELLED
    service_request.cancelled_at = cancellation_time
    service_request.updated_at = cancellation_time

    ProviderMatch.objects.filter(
        service_request=service_request,
        response_status=ProviderMatch.ResponseStatus.PENDING,
    ).update(
        response_status=ProviderMatch.ResponseStatus.CLOSED,
        responded_at=cancellation_time,
    )
    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.CANCELLED,
        changed_by=driver,
        note="The Driver cancelled the request before acceptance.",
    )
    return service_request
