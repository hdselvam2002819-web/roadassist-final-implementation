"""Server-authoritative garage readiness and transactional capability writes."""

from math import isfinite

from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import IntegrityError, transaction
from rest_framework.exceptions import APIException, NotFound, ValidationError

from service_requests.safety import AssistanceType
from vehicles.models import Vehicle
from vehicles.makes import normalize_makes

from .models import ProviderCapability, ProviderProfile


class CapabilityConflict(APIException):
    status_code = 409
    default_detail = (
        "This declaration already exists or changed concurrently. "
        "Refresh the garage capabilities before another action."
    )
    default_code = "capability_conflict"


def business_details_complete(profile):
    try:
        latitude = float(profile.latitude)
        longitude = float(profile.longitude)
    except (TypeError, ValueError, OverflowError):
        return False
    return bool(
        profile.provider_type == ProviderProfile.ProviderType.GARAGE
        and all(
            isinstance(value, str) and value.strip()
            for value in (
                profile.business_name,
                profile.contact_number,
                profile.address,
                profile.city_or_area,
            )
        )
        and isfinite(latitude)
        and isfinite(longitude)
        and -90 <= latitude <= 90
        and -180 <= longitude <= 180
        and type(profile.service_radius_km) is int
        and 1 <= profile.service_radius_km <= 100
    )


def capability_ready(capability):
    try:
        makes = normalize_makes(capability.supported_makes)
    except ValueError:
        return False
    fuels = capability.supported_fuel_types
    services = capability.assistance_types
    allowed_fuels = set(Vehicle.FuelType.values) - {Vehicle.FuelType.OTHER}
    return bool(
        capability.is_active
        and capability.issue_category.is_active
        and (
            capability.fault_area_id is None
            or (
                capability.fault_area.is_active
                and capability.fault_area.issue_category_id
                == capability.issue_category_id
            )
        )
        and capability.vehicle_type in Vehicle.VehicleType.values
        and isinstance(fuels, list)
        and fuels
        and all(isinstance(value, str) and value in allowed_fuels for value in fuels)
        and len(fuels) == len(set(fuels))
        and isinstance(services, list)
        and services
        and all(
            isinstance(value, str) and value in AssistanceType.values
            for value in services
        )
        and len(services) == len(set(services))
        and AssistanceType.ASSESSMENT in services
        and (
            (capability.supports_all_makes and not makes)
            or (not capability.supports_all_makes and bool(makes))
        )
    )


def garage_readiness(profile):
    details = business_details_complete(profile)
    capabilities = (
        list(profile.capabilities.select_related("issue_category", "fault_area"))
        if profile.pk
        else []
    )
    capable = any(capability_ready(item) for item in capabilities)
    setup_complete = details and capable
    account_ready = bool(profile.user.is_active and profile.user.role == "provider")
    blockers = []
    if profile.provider_type != ProviderProfile.ProviderType.GARAGE:
        blockers.append("garage_type")
    if not account_ready:
        blockers.append("account_inactive")
    if not profile.is_active:
        blockers.append("business_inactive")
    if not details:
        blockers.append("business_details")
    if not capable:
        blockers.append("capabilities")
    if not profile.is_verified:
        blockers.append("admin_approval")
    return {
        "business_details_complete": details,
        "capabilities_ready": capable,
        "setup_complete": setup_complete,
        "approved": profile.is_verified,
        "can_be_available": not blockers,
        "blockers": blockers,
    }


def reconcile_availability(profile):
    """Only turn OFF stale availability; never implicitly turn a garage ON."""
    if profile.is_available and not garage_readiness(profile)["can_be_available"]:
        profile.is_available = False


def _validate_model(instance):
    try:
        instance.full_clean(validate_unique=False, validate_constraints=False)
    except DjangoValidationError as error:
        raise ValidationError(
            error.message_dict
            if hasattr(error, "message_dict")
            else {"detail": error.messages}
        ) from None


@transaction.atomic
def set_availability(profile_id, enabled):
    profile = (
        ProviderProfile.objects.select_for_update()
        .select_related("user")
        .get(pk=profile_id)
    )
    if enabled:
        readiness = garage_readiness(profile)
        if not readiness["can_be_available"]:
            raise ValidationError(
                {
                    "is_available": (
                        "Complete garage readiness and obtain Admin approval "
                        "before becoming available."
                    ),
                    "blockers": readiness["blockers"],
                }
            )
    # A provider can always go OFF, even if no longer approved.
    profile.is_available = enabled
    profile.save(update_fields=["is_available", "updated_at"])
    return profile


@transaction.atomic
def save_capability(profile_id, values, capability_id=None):
    profile = (
        ProviderProfile.objects.select_for_update()
        .select_related("user")
        .get(pk=profile_id)
    )
    if profile.provider_type != ProviderProfile.ProviderType.GARAGE:
        raise ValidationError({"detail": "New capability management is Garage-only."})

    creating = capability_id is None
    if creating:
        capability = ProviderCapability(provider_profile=profile)
    else:
        try:
            capability = (
                # Fault area is optional. Lock only the capability row to
                # avoid PostgreSQL's nullable outer-join FOR UPDATE error.
                ProviderCapability.objects.select_for_update(of=("self",))
                .select_related("issue_category", "fault_area")
                .get(pk=capability_id, provider_profile=profile)
            )
        except ProviderCapability.DoesNotExist:
            raise NotFound("The capability was not found.") from None
    allowed = {
        "issue_category",
        "fault_area",
        "vehicle_type",
        "notes",
        "supported_fuel_types",
        "assistance_types",
        "supported_makes",
        "supports_all_makes",
        "is_active",
        "can_handle_emergency",
    }
    if any(key not in allowed for key in values):
        raise ValidationError({"detail": "Unsupported capability fields."})
    if values.get("can_handle_emergency"):
        raise ValidationError(
            {"can_handle_emergency": "Emergency-specific capability is unavailable."}
        )
    for field, value in values.items():
        setattr(capability, field, value)
    capability.can_handle_emergency = False
    if creating and "assistance_types" not in values:
        capability.assistance_types = [AssistanceType.ASSESSMENT]

    _validate_model(capability)
    if creating or capability.is_active:
        if not capability.issue_category.is_active:
            raise ValidationError(
                {"issue_category": "Select an active issue category."}
            )
        if capability.fault_area_id and not capability.fault_area.is_active:
            raise ValidationError({"fault_area": "Select an active fault area."})
        if capability.declaration_key is None:
            raise ValidationError(
                {
                    "detail": (
                        "Declare supported makes or All makes, supported fuels "
                        "and assistance services before saving/enabling."
                    )
                }
            )

    if capability.declaration_key is not None:
        duplicate = ProviderCapability.objects.filter(
            provider_profile=profile,
            declaration_key=capability.declaration_key,
        )
        if capability.pk:
            duplicate = duplicate.exclude(pk=capability.pk)
        if duplicate.exists():
            raise CapabilityConflict()
    try:
        with transaction.atomic():
            capability.save()
    except IntegrityError:
        raise CapabilityConflict() from None

    # Business approval verifies the Garage, not each self-declared skill.
    # Adding or editing an ordinary capability must not remove approval or
    # suspend otherwise eligible matching for existing capabilities.
    # A change that leaves no qualifying active capability still turns OFF
    # availability; accepted jobs and business approval are unaffected.
    reconcile_availability(profile)
    profile.save(update_fields=["is_available", "updated_at"])
    return capability


@transaction.atomic
def save_capability_batch(profile_id, validated_data):
    # A nested conflict rolls back every declaration and readiness mutation.
    ProviderProfile.objects.select_for_update().get(pk=profile_id)
    values = dict(validated_data)
    category_ids = values.pop("issue_category_ids")
    from diagnostics.models import IssueCategory

    categories = {
        category.pk: category
        for category in IssueCategory.objects.filter(
            pk__in=category_ids, is_active=True
        )
    }
    if len(categories) != len(category_ids):
        raise ValidationError(
            {"issue_category_ids": "Select only active issue categories."}
        )
    saved = []
    for category_id in category_ids:
        saved.append(
            save_capability(
                profile_id,
                {
                    **values,
                    "issue_category": categories[category_id],
                    "fault_area": None,
                    "is_active": True,
                },
            )
        )
    return saved
