from math import ceil

from django.core.exceptions import ValidationError
from django.utils import timezone

from service_requests.models import ServiceRequest
from service_requests.safety import (
    new_request_context,
    request_matching_context,
)

from .models import ProviderMatch
from .services import (
    MATCH_RETRY_COOLDOWN,
    MAX_OFFERS_PER_PROVIDER,
    OFFER_RESPONSE_WINDOW,
    evaluate_declared_capability,
    provider_offer_counts,
    rank_provider_candidates,
)


def offer_deadline(offer):
    if offer.expires_at is not None:
        return offer.expires_at

    if offer.service_request.assistance_type is None:
        return None

    return offer.created_at + OFFER_RESPONSE_WINDOW


def offer_is_actionable(offer, *, now=None):
    now = now or timezone.now()
    request = offer.service_request

    if (
        offer.response_status != ProviderMatch.ResponseStatus.PENDING
        or request.status != ServiceRequest.Status.MATCHED
        or request.accepted_provider_id is not None
        or offer.matching_round != request.matching_revision
        or offer.matched_capability.provider_profile_id != offer.provider_profile_id
    ):
        return False

    deadline = offer_deadline(offer)

    if deadline is not None and deadline <= now:
        return False

    try:
        context = request_matching_context(request)

        return (
            evaluate_declared_capability(
                request,
                offer.matched_capability,
                context,
            )
            is not None
        )
    except ValidationError:
        return False


def matching_state(request, *, now=None):
    """Read-only matching state; GET does not expire database rows."""
    now = now or timezone.now()

    result = {
        "state": "closed",
        "pending_count": 0,
        "can_retry": False,
        "revision": request.matching_revision,
        "retry_after_seconds": 0,
        "reason": "closed",
        "eligible_provider_count": 0,
        "offer_limit": MAX_OFFERS_PER_PROVIDER,
    }

    if request.accepted_provider_id is not None or request.status not in (
        ServiceRequest.Status.REQUESTED,
        ServiceRequest.Status.MATCHED,
    ):
        return result

    offers = list(
        request.provider_matches.filter(
            matching_round=request.matching_revision
        ).select_related(
            "matched_capability__provider_profile__user",
            "matched_capability__issue_category",
            "matched_capability__fault_area",
        )
    )

    for offer in offers:
        offer.service_request = request

    pending = sum(offer_is_actionable(offer, now=now) for offer in offers)

    result["pending_count"] = pending

    if pending:
        result.update(state="waiting", reason="pending")
        return result

    if not offers:
        state = "no_match"
    elif all(
        offer.response_status == ProviderMatch.ResponseStatus.REJECTED
        for offer in offers
    ):
        state = "declined"
    elif any(
        offer.response_status == ProviderMatch.ResponseStatus.EXPIRED
        or (
            offer.response_status == ProviderMatch.ResponseStatus.PENDING
            and offer_deadline(offer) is not None
            and offer_deadline(offer) <= now
        )
        for offer in offers
    ):
        state = "expired"
    else:
        state = "unavailable"

    result["state"] = state

    if request.assistance_type is None:
        result["reason"] = "legacy"
        return result

    try:
        context = request_matching_context(request)
        new_request_context(request.issue_report)
    except ValidationError:
        result["reason"] = "context"
        return result

    if context["emergency"]:
        result["reason"] = "emergency"
        return result

    report = request.issue_report

    if (
        not request.driver.is_active
        or request.driver.role != "driver"
        or request.vehicle.driver_id != request.driver_id
        or not request.vehicle.is_active
        or report.is_resolved
        or report.troubleshooting_status == report.TroubleshootingStatus.RESOLVED
        or not request.issue_category.is_active
        or (
            request.possible_fault_area_id is not None
            and not request.possible_fault_area.is_active
        )
    ):
        result["reason"] = "context"
        return result

    # Import here to avoid a module-import cycle.
    from service_requests.services import get_blocking_request

    if (
        get_blocking_request(
            request.driver,
            exclude_request_id=request.pk,
        )
        is not None
    ):
        result["reason"] = "another_request"
        return result

    try:
        candidates = rank_provider_candidates(request)
    except ValidationError:
        result["reason"] = "context"
        return result

    counts = provider_offer_counts(request)

    remaining = [
        item
        for item in candidates
        if counts.get(
            item["provider_profile"].pk,
            0,
        )
        < MAX_OFFERS_PER_PROVIDER
    ]

    result["eligible_provider_count"] = len(remaining)

    capped_candidates = len(candidates) - len(remaining)

    all_historical_providers_capped = bool(counts) and all(
        total >= MAX_OFFERS_PER_PROVIDER for total in counts.values()
    )

    if not remaining and (capped_candidates or all_historical_providers_capped):
        result["reason"] = "offer_limit"
        return result

    # Let the Driver explicitly search again immediately when no suitable
    # Provider was found or every current offer was declined. A no-match
    # result creates no fabricated offers; the request remains available for
    # another deliberate search. The revision/CAS guard prevents duplicate
    # submissions for the same round, while the offer-limit guard above still
    # prevents a third offer to any Provider. Expired/unavailable rounds keep
    # the normal cooldown.
    immediately_retryable_states = {"no_match", "declined"}

    if (
        state not in immediately_retryable_states
        and request.last_matching_attempt_at is not None
    ):
        seconds = (
            request.last_matching_attempt_at + MATCH_RETRY_COOLDOWN - now
        ).total_seconds()

        result["retry_after_seconds"] = max(
            0,
            ceil(seconds),
        )

    if result["retry_after_seconds"]:
        result["reason"] = "cooldown"
    else:
        result.update(
            can_retry=True,
            reason="ready",
        )

    return result
