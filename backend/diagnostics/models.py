from django.conf import settings
from django.core.exceptions import ValidationError
from django.core.validators import RegexValidator
from django.db import models

from vehicles.models import Vehicle


class SeverityLevel(models.TextChoices):
    LOW = "low", "Low"
    MEDIUM = "medium", "Medium"
    HIGH = "high", "High"
    EMERGENCY = "emergency", "Emergency"


class IssueCategory(models.Model):
    name = models.CharField(max_length=100, unique=True)
    code = models.CharField(
        max_length=64,
        unique=True,
        blank=True,
        null=True,
        default=None,
        validators=[
            RegexValidator(
                regex=r"\A[a-z][a-z0-9_]*\Z",
                message=(
                    "Use lowercase letters, numbers and underscores, "
                    "starting with a letter."
                ),
            ),
        ],
        help_text=(
            "Stable diagnostic catalogue code. Leave unassigned until "
            "the mapping has been reviewed."
        ),
    )
    description = models.TextField(blank=True)
    is_active = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        ordering = ["name"]
        verbose_name_plural = "Issue categories"

    def __str__(self):
        return self.name


class FaultArea(models.Model):
    issue_category = models.ForeignKey(
        IssueCategory,
        on_delete=models.PROTECT,
        related_name="fault_areas",
    )
    name = models.CharField(max_length=100)
    code = models.CharField(
        max_length=64,
        blank=True,
        null=True,
        default=None,
        validators=[
            RegexValidator(
                regex=r"\A[a-z][a-z0-9_]*\Z",
                message=(
                    "Use lowercase letters, numbers and underscores, "
                    "starting with a letter."
                ),
            ),
        ],
        help_text=(
            "Stable diagnostic catalogue code within this issue category. "
            "Leave unassigned until the mapping has been reviewed."
        ),
    )
    description = models.TextField(blank=True)
    is_active = models.BooleanField(default=True)

    class Meta:
        ordering = ["issue_category__name", "name"]
        constraints = [
            models.UniqueConstraint(
                fields=["issue_category", "name"],
                name="unique_fault_area_per_category",
            ),
            models.UniqueConstraint(
                fields=["issue_category", "code"],
                name="unique_fault_code_per_category",
            ),
        ]

    def __str__(self):
        return f"{self.issue_category.name} - {self.name}"


class TroubleshootingRule(models.Model):
    issue_category = models.ForeignKey(
        IssueCategory,
        on_delete=models.PROTECT,
        related_name="troubleshooting_rules",
    )
    fault_area = models.ForeignKey(
        FaultArea,
        on_delete=models.PROTECT,
        related_name="troubleshooting_rules",
        blank=True,
        null=True,
    )
    symptom_keywords = models.TextField(
        help_text="Enter useful symptoms or keywords, separated by commas."
    )
    condition_text = models.TextField(
        help_text="Describe when this rule should be used."
    )
    guidance = models.TextField(
        help_text="Safe troubleshooting guidance shown to the driver."
    )
    safety_warning = models.TextField(blank=True)
    severity_level = models.CharField(
        max_length=20,
        choices=SeverityLevel.choices,
        default=SeverityLevel.MEDIUM,
    )
    requires_assistance = models.BooleanField(default=False)
    priority = models.PositiveIntegerField(
        default=1, help_text="Lower numbers are checked first."
    )
    is_active = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["priority", "id"]

    def clean(self):
        super().clean()

        if (
            self.fault_area_id
            and self.issue_category_id
            and self.fault_area.issue_category_id != self.issue_category_id
        ):
            raise ValidationError(
                {
                    "fault_area": (
                        "The selected fault area must belong to the selected issue category."
                    ),
                }
            )

    def __str__(self):
        fault_area_name = self.fault_area.name if self.fault_area else "General"
        return (
            f"{self.issue_category.name} - {fault_area_name} (Priority {self.priority})"
        )


class IssueReport(models.Model):
    class TroubleshootingStatus(models.TextChoices):
        NOT_STARTED = "not_started", "Not started"
        GUIDANCE_SHOWN = "guidance_shown", "Guidance shown"
        RESOLVED = "resolved", "Resolved"
        UNRESOLVED = "unresolved", "Unresolved"
        SKIPPED = "skipped", "Skipped"

    driver = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.PROTECT,
        related_name="issue_reports",
        limit_choices_to={"role": "driver"},
    )
    vehicle = models.ForeignKey(
        Vehicle,
        on_delete=models.PROTECT,
        related_name="issue_reports",
    )
    issue_category = models.ForeignKey(
        IssueCategory,
        on_delete=models.PROTECT,
        related_name="issue_reports",
    )
    possible_fault_area = models.ForeignKey(
        FaultArea,
        on_delete=models.PROTECT,
        related_name="issue_reports",
        blank=True,
        null=True,
    )
    matched_rule = models.ForeignKey(
        TroubleshootingRule,
        on_delete=models.SET_NULL,
        related_name="issue_reports",
        blank=True,
        null=True,
    )
    submission_id = models.UUIDField(
        blank=True,
        null=True,
        default=None,
        editable=False,
        help_text=(
            "Client submission identifier for duplicate protection. "
            "Unassigned for legacy reports."
        ),
    )
    submission_fingerprint = models.CharField(
        max_length=64,
        blank=True,
        null=True,
        default=None,
        editable=False,
        help_text=(
            "Server-generated SHA-256 fingerprint of the canonical "
            "submission payload. Unassigned for legacy reports."
        ),
    )
    diagnostic_snapshot = models.JSONField(
        blank=True,
        null=True,
        default=None,
        editable=False,
        help_text=(
            "Stored diagnostic inputs, evaluated rules and preliminary "
            "guidance. Unassigned until captured by an approved workflow."
        ),
    )
    description = models.TextField()
    symptoms = models.TextField(blank=True)
    troubleshooting_result = models.TextField(blank=True)
    recommended_action = models.TextField(blank=True)
    safety_warning = models.TextField(blank=True)
    severity_level = models.CharField(
        max_length=20,
        choices=SeverityLevel.choices,
        default=SeverityLevel.MEDIUM,
    )
    troubleshooting_status = models.CharField(
        max_length=20,
        choices=TroubleshootingStatus.choices,
        default=TroubleshootingStatus.NOT_STARTED,
    )
    is_resolved = models.BooleanField(default=False)
    assistance_requested = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["-created_at"]
        constraints = [
            models.UniqueConstraint(
                fields=["driver", "submission_id"],
                name="unique_submission_per_driver",
            ),
        ]

    def clean(self):
        super().clean()

        errors = {}

        if (
            self.vehicle_id
            and self.driver_id
            and self.vehicle.driver_id != self.driver_id
        ):
            errors["vehicle"] = (
                "The selected vehicle must belong to the selected driver."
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
            self.matched_rule_id
            and self.issue_category_id
            and self.matched_rule.issue_category_id != self.issue_category_id
        ):
            errors["matched_rule"] = (
                "The selected troubleshooting rule must belong to the selected issue category."
            )

        if (
            self.matched_rule_id
            and self.matched_rule.fault_area_id
            and self.possible_fault_area_id
            and self.matched_rule.fault_area_id != self.possible_fault_area_id
        ):
            errors["matched_rule"] = (
                "The matched rule fault area must match the selected possible fault area."
            )

        if errors:
            raise ValidationError(errors)

    def __str__(self):
        return (
            f"Issue Report #{self.id} - "
            f"{self.vehicle.registration_number} - "
            f"{self.issue_category.name}"
        )
