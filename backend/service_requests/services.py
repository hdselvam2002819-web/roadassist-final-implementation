from django.conf import settings
from django.contrib.auth import get_user_model
from django.core.exceptions import (
    ValidationError as DjangoValidationError,
)
from django.db import transaction
from django.utils import timezone

from diagnostics.models import IssueReport
from matching.models import ProviderMatch
from matching.services import (
    evaluate_declared_capability,
    generate_provider_matches,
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
    ServiceRequest.Status.ACCEPTED: (ServiceRequest.Status.ON_THE_WAY),
    ServiceRequest.Status.ON_THE_WAY: (ServiceRequest.Status.ARRIVED),
    ServiceRequest.Status.ARRIVED: (ServiceRequest.Status.IN_PROGRESS),
    ServiceRequest.Status.IN_PROGRESS: (
        ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION
    ),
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

        raise ServiceWorkflowError(detail)


def record_status_change(
    service_request,
    status,
    changed_by,
    note="",
):
    return RequestStatusHistory.objects.create(
        service_request=service_request,
        status=status,
        changed_by=changed_by,
        note=note,
    )


def get_blocking_request(driver):
    """
    Phase 4D rule.

    Active requests block another request. Completed requests also
    block because successful payment does not exist until Phase 7.

    Phase 7 should update this helper to check PaymentRecord before
    treating a completed request as blocking.
    """
    completed_request = (
        ServiceRequest.objects.filter(
            driver=driver,
            status=ServiceRequest.Status.COMPLETED,
        )
        .order_by("-requested_at")
        .first()
    )

    if completed_request is not None:
        return completed_request

    return (
        ServiceRequest.objects.filter(
            driver=driver,
            status__in=ACTIVE_BLOCKING_STATUSES,
        )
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
            IssueReport.objects.select_for_update()
            .select_related(
                "vehicle",
                "issue_category",
                "possible_fault_area",
            )
            .get(
                pk=issue_report_id,
                driver=driver,
            )
        )
    except IssueReport.DoesNotExist:
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "The selected IssueReport is unavailable or does not "
                    "belong to the authenticated Driver."
                ),
            }
        )

    if issue_report.vehicle.driver_id != driver.id:
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "The IssueReport vehicle does not belong to the "
                    "authenticated Driver."
                ),
            }
        )

    if not issue_report.vehicle.is_active:
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "Roadside assistance cannot be requested for an "
                    "inactive vehicle."
                ),
            }
        )

    if (
        issue_report.is_resolved
        or issue_report.troubleshooting_status
        == IssueReport.TroubleshootingStatus.RESOLVED
    ):
        raise ServiceWorkflowError(
            {
                "issue_report_id": (
                    "A resolved IssueReport cannot be used to request "
                    "roadside assistance."
                ),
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
                "issue_report_id": (
                    "A non-cancelled roadside service request already "
                    "exists for this IssueReport."
                ),
            }
        )

    blocking_request = get_blocking_request(driver)

    if blocking_request is not None:
        if blocking_request.status == ServiceRequest.Status.COMPLETED:
            raise ServiceWorkflowError(
                {
                    "detail": (
                        "Complete payment for your previous roadside "
                        "service before requesting another service."
                    ),
                }
            )

        raise ServiceWorkflowError(
            {
                "detail": ("You already have an active roadside service request."),
            }
        )

    requested_urgency = validated_data.get("urgency_level", "medium")
    requested_assistance_type = validated_data.get(
        "assistance_type",
        AssistanceType.ASSESSMENT,
    )

    if not isinstance(requested_urgency, str) or requested_urgency not in URGENCY_RANK:
        raise ServiceWorkflowError(
            {
                "urgency_level": "Enter a valid urgency level.",
            }
        )

    if requested_assistance_type not in AssistanceType.values:
        raise ServiceWorkflowError(
            {
                "assistance_type": "Select assessment or recovery.",
            }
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
                    "issue_report_id": (
                        "The structured diagnostic metadata is incomplete. "
                        "Repeat structured troubleshooting."
                    ),
                }
            )

        if not settings.ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED:
            raise ServiceWorkflowConflict(
                {
                    "issue_report_id": (
                        "Create a structured diagnostic report before "
                        "requesting new roadside assistance."
                    ),
                }
            )

        if requested_assistance_type != AssistanceType.ASSESSMENT:
            raise ServiceWorkflowConflict(
                {
                    "assistance_type": (
                        "An explicit recovery request requires a structured "
                        "diagnostic report."
                    ),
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
        breakdown_address=validated_data.get(
            "breakdown_address",
            "",
        ),
        breakdown_place_label=validated_data.get("breakdown_place_label"),
        breakdown_latitude=validated_data["breakdown_latitude"],
        breakdown_longitude=validated_data["breakdown_longitude"],
        status=ServiceRequest.Status.REQUESTED,
        urgency_level=effective_urgency,
        assistance_type=assistance_type,
        driver_notes=validated_data.get("driver_notes", ""),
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
    issue_report_update_fields = [
        "assistance_requested",
        "updated_at",
    ]

    if (
        issue_report.troubleshooting_status
        == IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN
    ):
        issue_report.troubleshooting_status = (
            IssueReport.TroubleshootingStatus.UNRESOLVED
        )
        issue_report.is_resolved = False
        issue_report_update_fields.extend(
            [
                "troubleshooting_status",
                "is_resolved",
            ]
        )

    run_model_validation(issue_report)
    issue_report.save(update_fields=issue_report_update_fields)

    try:
        provider_matches = generate_provider_matches(service_request)
    except DjangoValidationError as error:
        if hasattr(error, "message_dict"):
            detail = error.message_dict
        else:
            detail = {"detail": error.messages}

        raise ServiceWorkflowError(detail)

    if provider_matches:
        service_request.status = ServiceRequest.Status.MATCHED
        service_request.save(
            update_fields=[
                "status",
                "updated_at",
            ]
        )

        record_status_change(
            service_request=service_request,
            status=ServiceRequest.Status.MATCHED,
            changed_by=driver,
            note="Suitable Provider matches were generated.",
        )

    return service_request, len(provider_matches)


@transaction.atomic
def accept_provider_match(match_id, provider_user):
    try:
        provider_match = (
            ProviderMatch.objects.select_for_update()
            .select_related(
                "provider_profile",
                "service_request",
            )
            .get(
                pk=match_id,
                provider_profile__user=provider_user,
            )
        )
    except ProviderMatch.DoesNotExist:
        raise ServiceWorkflowNotFound("The Provider match was not found.")

    service_request = ServiceRequest.objects.select_for_update().get(
        pk=provider_match.service_request_id
    )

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
            .select_related(
                "provider_profile",
                "provider_profile__user",
            )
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

    if (
        evaluate_declared_capability(
            service_request,
            capability,
            context,
        )
        is None
    ):
        raise ServiceWorkflowConflict(
            "The Provider no longer satisfies this offer’s capability scope."
        )

    provider_match.matched_capability = capability

    response_time = timezone.now()

    provider_match.response_status = ProviderMatch.ResponseStatus.ACCEPTED
    provider_match.responded_at = response_time
    run_model_validation(provider_match)
    provider_match.save(
        update_fields=[
            "response_status",
            "responded_at",
        ]
    )

    service_request.accepted_provider = provider_profile
    service_request.status = ServiceRequest.Status.ACCEPTED
    service_request.accepted_at = response_time
    run_model_validation(service_request)
    service_request.save(
        update_fields=[
            "accepted_provider",
            "status",
            "accepted_at",
            "updated_at",
        ]
    )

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
    try:
        provider_match = (
            ProviderMatch.objects.select_for_update()
            .select_related("service_request")
            .get(
                pk=match_id,
                provider_profile__user=provider_user,
            )
        )
    except ProviderMatch.DoesNotExist:
        raise ServiceWorkflowNotFound("The Provider match was not found.")

    service_request = ServiceRequest.objects.select_for_update().get(
        pk=provider_match.service_request_id
    )

    if provider_match.response_status != ProviderMatch.ResponseStatus.PENDING:
        raise ServiceWorkflowConflict("This Provider match is no longer pending.")

    if service_request.accepted_provider_id is not None:
        raise ServiceWorkflowConflict("This request has already been accepted.")

    response_time = timezone.now()

    provider_match.response_status = ProviderMatch.ResponseStatus.REJECTED
    provider_match.responded_at = response_time
    run_model_validation(provider_match)
    provider_match.save(
        update_fields=[
            "response_status",
            "responded_at",
        ]
    )

    another_pending_match_exists = ProviderMatch.objects.filter(
        service_request=service_request,
        response_status=(ProviderMatch.ResponseStatus.PENDING),
    ).exists()

    if (
        not another_pending_match_exists
        and service_request.status == ServiceRequest.Status.MATCHED
    ):
        service_request.status = ServiceRequest.Status.REQUESTED
        service_request.save(
            update_fields=[
                "status",
                "updated_at",
            ]
        )

        record_status_change(
            service_request=service_request,
            status=ServiceRequest.Status.REQUESTED,
            changed_by=provider_user,
            note=(
                "All current Provider offers were declined. "
                "No automatic rematching was started."
            ),
        )

    return service_request, provider_match


@transaction.atomic
def transition_provider_status(
    service_request_id,
    provider_user,
    new_status,
    provider_notes=None,
):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            accepted_provider__user=provider_user,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The assigned service request was not found.")

    expected_status = VALID_PROVIDER_TRANSITIONS.get(service_request.status)

    if expected_status != new_status:
        raise ServiceWorkflowError(
            {
                "status": (
                    f"Cannot change status from "
                    f"{service_request.status} to {new_status}."
                ),
            }
        )

    service_request.status = new_status
    update_fields = [
        "status",
        "updated_at",
    ]

    if provider_notes is not None:
        service_request.provider_notes = provider_notes
        update_fields.append("provider_notes")

    service_request.save(update_fields=update_fields)

    if new_status == ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION:
        history_note = (
            "Provider marked the work as finished. " "Waiting for Driver confirmation."
        )
    else:
        history_note = f"Provider updated the request to {new_status}."

    record_status_change(
        service_request=service_request,
        status=new_status,
        changed_by=provider_user,
        note=history_note,
    )

    return service_request


@transaction.atomic
def confirm_driver_completion(
    service_request_id,
    driver,
):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            driver=driver,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The service request was not found.")

    if service_request.accepted_provider_id is None:
        raise ServiceWorkflowError("This request has no accepted Provider.")

    if service_request.status != ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION:
        raise ServiceWorkflowError(
            "Completion can only be confirmed after the Provider "
            "marks the work as finished."
        )

    service_request.status = ServiceRequest.Status.COMPLETED
    service_request.completed_at = timezone.now()
    service_request.save(
        update_fields=[
            "status",
            "completed_at",
            "updated_at",
        ]
    )

    record_status_change(
        service_request=service_request,
        status=ServiceRequest.Status.COMPLETED,
        changed_by=driver,
        note=("Driver confirmed that the requested roadside service " "was completed."),
    )

    return service_request


@transaction.atomic
def cancel_driver_request(
    service_request_id,
    driver,
):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=service_request_id,
            driver=driver,
        )
    except ServiceRequest.DoesNotExist:
        raise ServiceWorkflowNotFound("The service request was not found.")

    cancellable_statuses = (
        ServiceRequest.Status.REQUESTED,
        ServiceRequest.Status.MATCHED,
    )

    if service_request.status not in cancellable_statuses:
        raise ServiceWorkflowError(
            "A Driver may cancel only a requested or matched " "service request."
        )

    cancellation_time = timezone.now()

    service_request.status = ServiceRequest.Status.CANCELLED
    service_request.cancelled_at = cancellation_time
    service_request.save(
        update_fields=[
            "status",
            "cancelled_at",
            "updated_at",
        ]
    )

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
