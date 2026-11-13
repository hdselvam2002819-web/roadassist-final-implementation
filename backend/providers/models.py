from decimal import Decimal

from django.conf import settings
from django.core.exceptions import ValidationError
from django.core.validators import MaxValueValidator, MinValueValidator
from django.db import models

from diagnostics.models import FaultArea, IssueCategory
from vehicles.models import Vehicle
from service_requests.safety import AssistanceType


class ProviderProfile(models.Model):
    class ProviderType(models.TextChoices):
        GARAGE = "garage", "Garage"
        MECHANIC = "mechanic", "Mechanic"
        TOWING = "towing", "Towing Service"
        SERVICE_CENTER = "service_center", "Service Center"

    user = models.OneToOneField(
        settings.AUTH_USER_MODEL,
        on_delete=models.CASCADE,
        related_name="provider_profile",
        limit_choices_to={"role": "provider"},
    )
    provider_type = models.CharField(
        max_length=30,
        choices=ProviderType.choices,
        default=ProviderType.GARAGE,
    )
    business_name = models.CharField(max_length=150)
    contact_number = models.CharField(max_length=20)
    address = models.TextField()
    city_or_area = models.CharField(max_length=100)
    latitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        blank=True,
        null=True,
    )
    longitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        blank=True,
        null=True,
    )
    service_radius_km = models.PositiveIntegerField(
        default=15,
        validators=[
            MinValueValidator(1),
            MaxValueValidator(100),
        ],
        help_text="Maximum distance in kilometres the provider is willing to serve.",
    )
    description = models.TextField(blank=True)
    is_available = models.BooleanField(default=False)
    is_verified = models.BooleanField(default=False)
    is_active = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["business_name"]

    def clean(self):
        super().clean()
        errors = {}

        if self.user_id and self.user.role != "provider":
            errors["user"] = "The selected user must have the Provider role."

        if (self.latitude is None) != (self.longitude is None):
            errors["latitude"] = "Latitude and longitude must be entered together."
            errors["longitude"] = "Latitude and longitude must be entered together."

        if self.latitude is not None:
            if not Decimal("-90") <= self.latitude <= Decimal("90"):
                errors["latitude"] = "Latitude must be between -90 and 90."

        if self.longitude is not None:
            if not Decimal("-180") <= self.longitude <= Decimal("180"):
                errors["longitude"] = "Longitude must be between -180 and 180."

        if errors:
            raise ValidationError(errors)

    def __str__(self):
        return self.business_name


class ProviderCapability(models.Model):
    provider_profile = models.ForeignKey(
        ProviderProfile,
        on_delete=models.CASCADE,
        related_name="capabilities",
    )
    issue_category = models.ForeignKey(
        IssueCategory,
        on_delete=models.PROTECT,
        related_name="provider_capabilities",
    )
    fault_area = models.ForeignKey(
        FaultArea,
        on_delete=models.PROTECT,
        related_name="provider_capabilities",
        blank=True,
        null=True,
    )
    vehicle_type = models.CharField(
        max_length=20,
        choices=Vehicle.VehicleType.choices,
        default=Vehicle.VehicleType.CAR,
    )
    notes = models.TextField(blank=True)
    supported_fuel_types = models.JSONField(
        default=list,
        blank=True,
        help_text=(
            "Explicit supported fuels for this capability; " "empty means unrecorded."
        ),
    )
    assistance_types = models.JSONField(
        default=list,
        blank=True,
        help_text=("Explicit assessment/recovery services; " "empty means unrecorded."),
    )
    can_handle_emergency = models.BooleanField(default=False)
    is_active = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        verbose_name = "provider capability"
        verbose_name_plural = "provider capabilities"
        ordering = [
            "provider_profile__business_name",
            "issue_category__name",
            "vehicle_type",
        ]

    def clean(self):
        super().clean()
        errors = {}

        if (
            self.fault_area_id
            and self.issue_category_id
            and self.fault_area.issue_category_id != self.issue_category_id
        ):
            errors["fault_area"] = (
                "The selected fault area must belong to " "the selected issue category."
            )

        allowed_fuels = set(Vehicle.FuelType.values) - {
            Vehicle.FuelType.OTHER,
        }

        for field_name, allowed in (
            ("supported_fuel_types", allowed_fuels),
            ("assistance_types", set(AssistanceType.values)),
        ):
            values = getattr(self, field_name)

            if not isinstance(values, list) or any(
                not isinstance(value, str) or value not in allowed for value in values
            ):
                errors[field_name] = "Supply a list containing only supported choices."
            elif len(values) != len(set(values)):
                errors[field_name] = "Duplicate choices are not allowed."

        if errors:
            raise ValidationError(errors)

    def __str__(self):
        fault_area_name = self.fault_area.name if self.fault_area else "General"
        return (
            f"{self.provider_profile.business_name} - "
            f"{self.issue_category.name} - {fault_area_name}"
        )
