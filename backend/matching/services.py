from decimal import Decimal
from math import asin, cos, radians, sin, sqrt

from django.core.exceptions import ValidationError
from django.db import transaction

from providers.models import ProviderCapability

from .models import ProviderMatch


EARTH_RADIUS_KM = 6371
PROXIMITY_REFERENCE_KM = 15.0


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
        + cos(latitude_1)
        * cos(latitude_2)
        * sin(longitude_difference / 2) ** 2
    )

    haversine_value = max(0.0, min(1.0, haversine_value))

    central_angle = 2 * asin(sqrt(haversine_value))

    return EARTH_RADIUS_KM * central_angle


def get_fault_area_score(service_request, capability):
    """
    Return fault-area points or None when the capability is unsuitable.
    """
    request_fault_area = service_request.possible_fault_area

    if request_fault_area:
        if capability.fault_area_id:
            if capability.fault_area_id == request_fault_area.id:
                return 20, (
                    f'exact {request_fault_area.name} capability'
                )

            return None

        return 10, 'general capability for this issue category'

    return 15, (
        'suitable capability where no specific fault area was identified'
    )


def build_match_reason(
    service_request,
    provider,
    fault_reason,
    distance_km,
):
    vehicle_type = service_request.vehicle.get_vehicle_type_display()

    return (
        f'Matched {service_request.issue_category.name}; '
        f'{fault_reason}; '
        f'supports {vehicle_type}; '
        f'provider active, verified and available; '
        f'{distance_km:.2f} km away within '
        f'{provider.service_radius_km} km service radius.'
    )


@transaction.atomic
def generate_provider_matches(service_request):
    """
    Generate, rank, and save eligible providers for one ServiceRequest.

    Previous calculated matches for this request are replaced safely.
    The ServiceRequest status and accepted provider are not changed.
    """
    if not service_request.pk:
        raise ValidationError(
            'The ServiceRequest must be saved before matching.'
        )

    if (
        service_request.breakdown_latitude is None
        or service_request.breakdown_longitude is None
    ):
        raise ValidationError(
            'The ServiceRequest must have breakdown latitude and longitude.'
        )

    capabilities = (
        ProviderCapability.objects
        .select_related(
            'provider_profile',
            'issue_category',
            'fault_area',
        )
        .filter(
            is_active=True,
            issue_category=service_request.issue_category,
            vehicle_type=service_request.vehicle.vehicle_type,
            provider_profile__is_active=True,
            provider_profile__is_verified=True,
            provider_profile__is_available=True,
            provider_profile__latitude__isnull=False,
            provider_profile__longitude__isnull=False,
        )
        .order_by('provider_profile_id', 'id')
    )

    if service_request.urgency_level == 'emergency':
        capabilities = capabilities.filter(can_handle_emergency=True)

    best_candidate_by_provider = {}

    for capability in capabilities:
        provider = capability.provider_profile

        fault_result = get_fault_area_score(
            service_request,
            capability,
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
            1 - min(distance_km, PROXIMITY_REFERENCE_KM)
            / PROXIMITY_REFERENCE_KM
        )
        distance_score = max(0, min(15, distance_score))

        match_score = (
            30
            + 25
            + fault_score
            + 10
            + distance_score
        )

        rounded_distance = round(distance_km, 2)
        rounded_score = round(match_score, 2)

        candidate = {
            'provider_profile': provider,
            'matched_capability': capability,
            'distance_km': rounded_distance,
            'match_score': rounded_score,
            'match_reason': build_match_reason(
                service_request,
                provider,
                fault_reason,
                rounded_distance,
            ),
        }

        current_candidate = best_candidate_by_provider.get(provider.id)

        if current_candidate is None:
            best_candidate_by_provider[provider.id] = candidate
            continue

        current_sort_value = (
            current_candidate['match_score'],
            -current_candidate['distance_km'],
        )
        new_sort_value = (
            candidate['match_score'],
            -candidate['distance_km'],
        )

        if new_sort_value > current_sort_value:
            best_candidate_by_provider[provider.id] = candidate

    ranked_candidates = sorted(
        best_candidate_by_provider.values(),
        key=lambda candidate: (
            -candidate['match_score'],
            candidate['distance_km'],
            candidate['provider_profile'].id,
        ),
    )

    ProviderMatch.objects.filter(
        service_request=service_request
    ).delete()

    matches_to_create = []

    for rank, candidate in enumerate(ranked_candidates, start=1):
        provider_match = ProviderMatch(
            service_request=service_request,
            provider_profile=candidate['provider_profile'],
            matched_capability=candidate['matched_capability'],
            distance_km=Decimal(
                str(candidate['distance_km'])
            ),
            match_score=Decimal(
                str(candidate['match_score'])
            ),
            rank=rank,
            match_reason=candidate['match_reason'],
        )

        provider_match.full_clean()
        matches_to_create.append(provider_match)

    return ProviderMatch.objects.bulk_create(matches_to_create)