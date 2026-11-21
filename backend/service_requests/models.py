from decimal import Decimal

from django.core.validators import MaxLengthValidator, MinValueValidator


from django.conf import settings
from django.core.exceptions import ValidationError
from django.db import models
from django.utils import timezone

from diagnostics.models import FaultArea, IssueCategory, IssueReport
from providers.models import ProviderProfile
from vehicles.models import Vehicle
from .safety import AssistanceType


class UrgencyLevel(models.TextChoices):
    LOW = "low", "Low"
    MEDIUM = "medium", "Medium"
    HIGH = "high", "High"
    EMERGENCY = "emergency", "Emergency"


class ServiceRequest(models.Model):
    class Status(models.TextChoices):
        DRAFT = "draft", "Draft"
        REQUESTED = "requested", "Requested"
        MATCHED = "matched", "Matched"
        ACCEPTED = "accepted", "Accepted"
        REJECTED = "rejected", "Rejected"
        ON_THE_WAY = "on_the_way", "On the way"
        ARRIVED = "arrived", "Arrived"
        IN_PROGRESS = "in_progress", "In progress"
        AWAITING_DRIVER_CONFIRMATION = (
            "awaiting_driver_confirmation",
            "Awaiting driver confirmation",
        )
        COMPLETED = "completed", "Completed"
        CANCELLED = "cancelled", "Cancelled"

    issue_report = models.ForeignKey(
        IssueReport,
        on_delete=models.PROTECT,
        related_name="service_requests",
    )
    driver = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.PROTECT,
        related_name="service_requests",
        limit_choices_to={"role": "driver"},
    )
    vehicle = models.ForeignKey(
        Vehicle,
        on_delete=models.PROTECT,
        related_name="service_requests",
    )
    issue_category = models.ForeignKey(
        IssueCategory,
        on_delete=models.PROTECT,
        related_name="service_requests",
    )
    possible_fault_area = models.ForeignKey(
        FaultArea,
        on_delete=models.PROTECT,
        related_name="service_requests",
        blank=True,
        null=True,
    )
    accepted_provider = models.ForeignKey(
        ProviderProfile,
        on_delete=models.PROTECT,
        related_name="accepted_service_requests",
        blank=True,
        null=True,
    )
    breakdown_address = models.TextField(blank=True)
    breakdown_place_label = models.CharField(
        max_length=500,
        null=True,
        blank=True,
        default=None,
        help_text="Optional client-selected place label; not a verified address.",
    )
    breakdown_latitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        blank=True,
        null=True,
    )
    breakdown_longitude = models.DecimalField(
        max_digits=9,
        decimal_places=6,
        blank=True,
        null=True,
    )
    status = models.CharField(
        max_length=30,
        choices=Status.choices,
        default=Status.REQUESTED,
    )
    urgency_level = models.CharField(
        max_length=20,
        choices=UrgencyLevel.choices,
        default=UrgencyLevel.MEDIUM,
    )
    assistance_type = models.CharField(
        max_length=16,
        choices=AssistanceType.choices,
        null=True,
        blank=True,
        default=None,
        help_text="NULL is reserved for pre-cutover requests.",
    )

    driver_notes = models.TextField(blank=True)
    provider_notes = models.TextField(blank=True)

    # Request-specific contact, supplied by the assigned garage. These remain
    # blank for older/historical requests and must not appear in incoming offers.
    assigned_mechanic_name = models.CharField(max_length=120, blank=True, default="")
    assigned_mechanic_phone = models.CharField(max_length=25, blank=True, default="")
    assigned_mechanic_location_url = models.URLField(
        max_length=2048, blank=True, default=""
    )
    assigned_mechanic_updated_at = models.DateTimeField(blank=True, null=True)
    assigned_mechanic_consent_confirmed_at = models.DateTimeField(
        blank=True, null=True
    )

    final_service_charge = models.DecimalField(
        max_digits=10,
        decimal_places=2,
        null=True,
        blank=True,
        default=None,
        validators=[MinValueValidator(Decimal("0.00"))],
    )
    work_summary = models.TextField(
        blank=True,
        default="",
        validators=[MaxLengthValidator(2000)],
    )
    service_charge_revision = models.PositiveIntegerField(default=0)

    matching_revision = models.PositiveIntegerField(
        default=1,
        validators=[MinValueValidator(1)],
    )

    last_matching_attempt_at = models.DateTimeField(
        blank=True,
        null=True,
        default=None,
    )

    requested_at = models.DateTimeField(default=timezone.now)

    accepted_at = models.DateTimeField(blank=True, null=True)
    completed_at = models.DateTimeField(blank=True, null=True)
    cancelled_at = models.DateTimeField(blank=True, null=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["-requested_at"]
        constraints = [
            models.CheckConstraint(
                condition=(
                    models.Q(
                        final_service_charge__isnull=True,
                        work_summary="",
                        service_charge_revision=0,
                    )
                    | (
                        models.Q(
                            final_service_charge__isnull=False,
                            final_service_charge__gte=Decimal("0.00"),
                            service_charge_revision__gte=1,
                            status__in=[
                                "awaiting_driver_confirmation",
                                "completed",
                            ],
                        )
                        & ~models.Q(work_summary="")
                    )
                ),
                name="request_final_charge_valid",
            ),
        ]

    def clean(self):
        super().clean()

        errors = {}

        if self.driver_id and self.driver.role != "driver":
            errors["driver"] = "The selected user must have the Driver role."

        if (
            self.vehicle_id
            and self.driver_id
            and self.vehicle.driver_id != self.driver_id
        ):
            errors["vehicle"] = (
                "The selected vehicle must belong to the selected driver."
            )

        if (
            self.issue_report_id
            and self.driver_id
            and self.issue_report.driver_id != self.driver_id
        ):
            errors["issue_report"] = (
                "The selected IssueReport must belong to the selected driver."
            )

        if (
            self.issue_report_id
            and self.vehicle_id
            and self.issue_report.vehicle_id != self.vehicle_id
        ):
            errors["vehicle"] = (
                "The selected vehicle must match the IssueReport vehicle."
            )

        if (
            self.issue_report_id
            and self.issue_category_id
            and self.issue_report.issue_category_id != self.issue_category_id
        ):
            errors["issue_category"] = (
                "The selected issue category must match the IssueReport category."
            )

        if (
            self.possible_fault_area_id
            and self.issue_category_id
            and self.possible_fault_area.issue_category_id != self.issue_category_id
        ):
            errors["possible_fault_area"] = (
                "The selected fault area must belong to the selected issue category."
            )

        if (
            self.issue_report_id
            and self.issue_report.possible_fault_area_id
            and self.possible_fault_area_id
            and self.issue_report.possible_fault_area_id != self.possible_fault_area_id
        ):
            errors["possible_fault_area"] = (
                "The selected fault area must match the IssueReport fault area."
            )

        if self.accepted_provider_id:
            if not self.accepted_provider.is_active:
                errors["accepted_provider"] = "The selected provider must be active."
            elif not self.accepted_provider.is_verified:
                errors["accepted_provider"] = "The selected provider must be verified."
            elif not self.accepted_provider.is_available:
                errors["accepted_provider"] = "The selected provider must be available."

        if (self.breakdown_latitude is None) != (self.breakdown_longitude is None):
            errors["breakdown_latitude"] = (
                "Breakdown latitude and longitude must be entered together."
            )
            errors["breakdown_longitude"] = (
                "Breakdown latitude and longitude must be entered together."
            )

        if self.breakdown_latitude is not None:
            if not Decimal("-90") <= self.breakdown_latitude <= Decimal("90"):
                errors["breakdown_latitude"] = (
                    "Breakdown latitude must be between -90 and 90."
                )

        if self.breakdown_longitude is not None:
            if not Decimal("-180") <= self.breakdown_longitude <= Decimal("180"):
                errors["breakdown_longitude"] = (
                    "Breakdown longitude must be between -180 and 180."
                )

        if self.pk:
            original = (
                type(self)
                .objects.filter(pk=self.pk)
                .values(
                    "status",
                    "final_service_charge",
                    "work_summary",
                    "service_charge_revision",
                )
                .first()
            )
            if (
                original is not None
                and original["final_service_charge"] is not None
                and (
                    self.final_service_charge != original["final_service_charge"]
                    or self.work_summary != original["work_summary"]
                    or self.service_charge_revision
                    != original["service_charge_revision"]
                )
            ):
                if original["status"] == self.Status.COMPLETED:
                    message = "Confirmed financial information cannot be changed."
                else:
                    message = (
                        "Use the accepted Provider's charge-correction "
                        "operation while awaiting Driver confirmation."
                    )
                errors["final_service_charge"] = message

        if errors:
            raise ValidationError(errors)

    @property
    def service_charge_currency(self):
        return "LKR" if self.final_service_charge is not None else None

    @property
    def capability_scope(self):
        if self.assistance_type is None:
            return "legacy_fuel_and_service_scope_unrecorded"
        return "declared_fuel_and_service_type"

    def __str__(self):
        return (
            f"Service Request #{self.id} - "
            f"{self.vehicle.registration_number} - {self.status}"
        )


class RequestStatusHistory(models.Model):
    service_request = models.ForeignKey(
        ServiceRequest,
        on_delete=models.CASCADE,
        related_name="status_history",
    )
    status = models.CharField(
        max_length=30,
        choices=ServiceRequest.Status.choices,
    )
    changed_by = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.SET_NULL,
        related_name="service_request_status_changes",
        blank=True,
        null=True,
    )
    note = models.TextField(blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        verbose_name = "request status history"
        verbose_name_plural = "request status histories"
        ordering = ["created_at"]

    def __str__(self):
        return f"{self.service_request} - {self.status}"
