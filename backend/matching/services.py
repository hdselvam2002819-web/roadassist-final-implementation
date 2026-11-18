from datetime import timedelta
from decimal import Decimal
from math import asin, cos, isfinite, radians, sin, sqrt

from django.core.exceptions import ValidationError
from django.db import transaction
from django.db.models import Count, Max
from django.utils import timezone

from providers.models import ProviderCapability, ProviderProfile
from providers.services import business_details_complete
from vehicles.makes import supports_vehicle_make

from .models import ProviderMatch

from service_requests.safety import (
    AssistanceType,
    request_matching_context,
)

EARTH_RADIUS_KM = 6371
PROXIMITY_REFERENCE_KM = 15.0

MAX_OFFERS_PER_PROVIDER = 2
OFFER_RESPONSE_WINDOW = timedelta(minutes=5)
MATCH_RETRY_COOLDOWN = timedelta(seconds=60)


def calculate_distance_km(
    latitude_1,
    longitude_1,
    latitude_2,
    longitude_2,
):
    """
    Calculate approximate straight-line distance between two GPS points.
    The returned value is measured in kilometres.
    """
    latitude_1 = radians(float(latitude_1))
    longitude_1 = radians(float(longitude_1))
    latitude_2 = radians(float(latitude_2))
    longitude_2 = radians(float(longitude_2))

    latitude_difference = latitude_2 - latitude_1
    longitude_difference = longitude_2 - longitude_1

    haversine_value = (
        sin(latitude_difference / 2) ** 2
        + cos(latitude_1) * cos(latitude_2) * sin(longitude_difference / 2) ** 2
    )

    haversine_value = max(0.0, min(1.0, haversine_value))

    central_angle = 2 * asin(sqrt(haversine_value))

    return EARTH_RADIUS_KM * central_angle


def get_fault_area_score(service_request, capability, *, legacy=False):
    request_fault_area = service_request.possible_fault_area

    if request_fault_area is not None:
        if capability.fault_area_id is not None:
            if capability.fault_area_id == request_fault_area.pk:
                return 20, (f"declared {request_fault_area.name} capability")
            return None

        return 10, "declared general capability for this issue category"

    if capability.fault_area_id is not None:
        if legacy:
            # Preserve the scope of an already-issued legacy offer.
            # Do not describe this as a new general capability declaration.
            return 15, "legacy limited component capability"
        return None

    return 15, "declared general capability; no specific fault identified"


def evaluate_declared_capability(service_request, capability, context):
    """
    Revalidate declared compatibility, including geography and current approval.

    Emergency-specific garage response is outside this prototype; keep
    authoritative severity and warnings unchanged without issuing unsafe offers.
    """
    provider = capability.provider_profile

    if (
        context["emergency"]
        or provider.provider_type != ProviderProfile.ProviderType.GARAGE
        or not business_details_complete(provider)
        or not supports_vehicle_make(capability, service_request.vehicle.make)
        or not capability.is_active
        or capability.issue_category_id != service_request.issue_category_id
        or capability.vehicle_type != context["vehicle_type"]
        or not provider.is_active
        or not provider.is_verified
        or not provider.is_available
        or not provider.user.is_active
        or provider.user.role != "provider"
        or (
            capability.fault_area_id is not None
            and capability.fault_area.issue_category_id != capability.issue_category_id
        )
    ):
        return None

    if not context["legacy"] and (
        not service_request.issue_category.is_active
        or (
            service_request.possible_fault_area_id is not None
            and not service_request.possible_fault_area.is_active
        )
        or not capability.issue_category.is_active
        or (
            capability.fault_area_id is not None and not capability.fault_area.is_active
        )
    ):
        return None

    fuels = capability.supported_fuel_types
    services = capability.assistance_types

    if not isinstance(fuels, list) or not isinstance(services, list):
        return None

    if context["legacy"]:
        # Empty migrated fields do not invalidate an existing offer.
        # A later explicit fuel restriction is nevertheless respected.
        if fuels and context["fuel_type"] not in fuels:
            return None
    else:
        if (
            context["fuel_type"] not in fuels
            or context["assistance_type"] not in services
        ):
            return None
    if not context["legacy"]:
        try:
            latitude = float(provider.latitude)
            longitude = float(provider.longitude)
            target_latitude = float(service_request.breakdown_latitude)
            target_longitude = float(service_request.breakdown_longitude)
            radius_km = float(provider.service_radius_km)
        except (TypeError, ValueError, OverflowError):
            return None

        values = (
            latitude,
            longitude,
            target_latitude,
            target_longitude,
            radius_km,
        )

        if (
            not all(isfinite(value) for value in values)
            or not -90 <= latitude <= 90
            or not -180 <= longitude <= 180
            or not -90 <= target_latitude <= 90
            or not -180 <= target_longitude <= 180
            or radius_km <= 0
        ):
            return None

        distance_km = calculate_distance_km(
            target_latitude,
            target_longitude,
            latitude,
            longitude,
        )

        if not isfinite(distance_km) or distance_km > radius_km:
            return None

    return get_fault_area_score(
        service_request,
        capability,
        legacy=context["legacy"],
    )


def build_match_reason(
    service_request,
    provider,
    fault_reason,
    distance_km,
    context,
):
    if context["legacy"]:
        scope = (
            "legacy capability scope; fuel compatibility and "
            "assessment/recovery service scope are not verified"
        )
    else:
        scope = (
            f'declared fuel {context["fuel_type"]}; '
            f'declared service {context["assistance_type"]}'
        )

    return (
        f"Matched {service_request.issue_category.name}; "
        f"{fault_reason}; "
        f'declared vehicle type {context["vehicle_type"]}; '
        f"{scope}; "
        f"provider active, verified and available; "
        f"{distance_km:.2f} km away at matching time within "
        f"{provider.service_radius_km} km service radius. "
        "Capability declarations do not establish emergency-rescue "
        "or dangerous high-voltage qualifications."
    )


def rank_provider_candidates(service_request, *, excluded_provider_ids=()):
    """Calculate eligible ranked candidates without changing stored offers."""
    if not service_request.pk:
        raise ValidationError("The ServiceRequest must be saved before matching.")

    if (
        service_request.breakdown_latitude is None
        or service_request.breakdown_longitude is None
    ):
        raise ValidationError(
            "The ServiceRequest must have breakdown latitude and longitude."
        )

    context = request_matching_context(service_request)

    capabilities = (
        ProviderCapability.objects.select_related(
            "provider_profile",
            "provider_profile__user",
            "issue_category",
            "fault_area",
        )
        .filter(
            is_active=True,
            issue_category=service_request.issue_category,
            vehicle_type=context["vehicle_type"],
            provider_profile__provider_type=ProviderProfile.ProviderType.GARAGE,
            provider_profile__is_active=True,
            provider_profile__is_verified=True,
            provider_profile__is_available=True,
            provider_profile__latitude__isnull=False,
            provider_profile__longitude__isnull=False,
            provider_profile__user__is_active=True,
            provider_profile__user__role="provider",
        )
        .exclude(provider_profile_id__in=excluded_provider_ids)
        .order_by("provider_profile_id", "id")
    )

    if context["emergency"]:
        capabilities = capabilities.none()

    best_candidate_by_provider = {}

    for capability in capabilities:
        provider = capability.provider_profile

        fault_result = evaluate_declared_capability(
            service_request,
            capability,
            context,
        )

        if fault_result is None:
            continue

        fault_score, fault_reason = fault_result

        service_radius_km = float(provider.service_radius_km)

        if service_radius_km <= 0:
            continue

        distance_km = calculate_distance_km(
            service_request.breakdown_latitude,
            service_request.breakdown_longitude,
            provider.latitude,
            provider.longitude,
        )

        if distance_km > service_radius_km:
            continue

        distance_score = 15 * (
            1 - min(distance_km, PROXIMITY_REFERENCE_KM) / PROXIMITY_REFERENCE_KM
        )
        distance_score = max(0, min(15, distance_score))

        match_score = 30 + 25 + fault_score + 10 + distance_score

        rounded_distance = round(distance_km, 2)
        rounded_score = round(match_score, 2)

        candidate = {
            "provider_profile": provider,
            "matched_capability": capability,
            "distance_km": rounded_distance,
            "match_score": rounded_score,
            "match_reason": build_match_reason(
                service_request,
                provider,
                fault_reason,
                rounded_distance,
                context=context,
            ),
        }

        current_candidate = best_candidate_by_provider.get(provider.id)

        if current_candidate is None:
            best_candidate_by_provider[provider.id] = candidate
            continue

        current_sort_value = (
            current_candidate["match_score"],
            -current_candidate["distance_km"],
        )
        new_sort_value = (
            candidate["match_score"],
            -candidate["distance_km"],
        )

        if new_sort_value > current_sort_value:
            best_candidate_by_provider[provider.id] = candidate

    return sorted(
        best_candidate_by_provider.values(),
        key=lambda candidate: (
            -candidate["match_score"],
            candidate["distance_km"],
            candidate["provider_profile"].id,
        ),
    )


def provider_offer_counts(service_request):
    """Count every historical offer, regardless of response status."""
    return dict(
        ProviderMatch.objects.filter(service_request=service_request)
        .order_by()
        .values("provider_profile_id")
        .annotate(total=Count("pk"))
        .values_list("provider_profile_id", "total")
    )


@transaction.atomic
def append_provider_matches(service_request, *, now=None):
    """
    Append one matching round without deleting historical offers.

    Database constraints independently enforce the two-offer limit
    and prevent duplicate offers within a matching round.
    """
    if (
        not service_request.pk
        or service_request.accepted_provider_id is not None
        or service_request.status != service_request.Status.REQUESTED
    ):
        raise ValidationError("This request is unavailable for a new search.")

    existing = ProviderMatch.objects.filter(service_request=service_request)

    if existing.filter(matching_round=service_request.matching_revision).exists():
        raise ValidationError("This search round already contains offers.")

    counts = provider_offer_counts(service_request)

    exhausted = [
        provider_id
        for provider_id, total in counts.items()
        if total >= MAX_OFFERS_PER_PROVIDER
    ]

    candidates = rank_provider_candidates(
        service_request,
        excluded_provider_ids=exhausted,
    )

    start_rank = (existing.aggregate(value=Max("rank"))["value"] or 0) + 1

    now = now or timezone.now()

    deadline = (
        now + OFFER_RESPONSE_WINDOW
        if service_request.assistance_type is not None
        else None
    )

    rows = []

    for rank, candidate in enumerate(
        candidates,
        start=start_rank,
    ):
        provider = candidate["provider_profile"]

        number = counts.get(provider.pk, 0) + 1

        if number > MAX_OFFERS_PER_PROVIDER:
            continue

        row = ProviderMatch(
            service_request=service_request,
            provider_profile=provider,
            matched_capability=candidate["matched_capability"],
            distance_km=Decimal(str(candidate["distance_km"])),
            match_score=Decimal(str(candidate["match_score"])),
            rank=rank,
            match_reason=candidate["match_reason"],
            matching_round=service_request.matching_revision,
            offer_number=number,
            expires_at=deadline,
        )

        row.full_clean(
            validate_unique=False,
            validate_constraints=False,
        )

        rows.append(row)

    return ProviderMatch.objects.bulk_create(rows)


@transaction.atomic
def generate_provider_matches(service_request):
    """
    Initial matching only.

    Never delete existing Provider offers or their history.
    Existing requests must use the guarded retry service.
    """
    if not service_request.pk:
        raise ValidationError("The ServiceRequest must be saved before matching.")

    if ProviderMatch.objects.filter(service_request=service_request).exists():
        raise ValidationError(
            "Existing offer history requires the guarded retry service."
        )

    return append_provider_matches(service_request)
