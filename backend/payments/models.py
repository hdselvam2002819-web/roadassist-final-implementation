"""One settlement per finished job, with separately auditable Checkout attempts."""
import uuid

from django.db import models
from django.db.models import Q
from django.utils import timezone


class PaymentRecord(models.Model):
    class Status(models.TextChoices):
        PENDING = "pending", "Pending payment"
        PAID = "paid", "Paid (Stripe test mode)"
        NO_CHARGE = "no_charge", "No payment required"

    service_request = models.OneToOneField(
        "service_requests.ServiceRequest",
        on_delete=models.PROTECT,
        related_name="payment_record",
    )
    amount_minor = models.PositiveBigIntegerField()
    currency = models.CharField(max_length=3, default="LKR")
    service_charge_revision = models.PositiveIntegerField()
    status = models.CharField(
        max_length=16, choices=Status.choices, default=Status.PENDING
    )
    paid_at = models.DateTimeField(null=True, blank=True)
    stripe_payment_intent_id = models.CharField(
        max_length=255, null=True, blank=True, unique=True
    )
    created_at = models.DateTimeField(default=timezone.now)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        constraints = [
            models.CheckConstraint(
                condition=(
                    Q(status="no_charge", amount_minor=0, paid_at__isnull=True)
                    | Q(status="pending", amount_minor__gt=0, paid_at__isnull=True)
                    | Q(status="paid", amount_minor__gt=0, paid_at__isnull=False)
                ),
                name="payment_record_state_consistent",
            ),
        ]

    def __str__(self):
        return f"Payment for request {self.service_request_id}: {self.status}"


class PaymentAttempt(models.Model):
    class Status(models.TextChoices):
        PREPARING = "preparing", "Creating Checkout"
        OPEN = "open", "Checkout open"
        PAID = "paid", "Paid"
        EXPIRED = "expired", "Expired"
        FAILED = "failed", "Failed"

    payment = models.ForeignKey(
        PaymentRecord, on_delete=models.PROTECT, related_name="attempts"
    )
    attempt_key = models.UUIDField(default=uuid.uuid4, unique=True, editable=False)
    status = models.CharField(
        max_length=12, choices=Status.choices, default=Status.PREPARING
    )
    stripe_session_id = models.CharField(
        max_length=255, null=True, blank=True, unique=True
    )
    checkout_url = models.URLField(max_length=2048, blank=True)
    expires_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(default=timezone.now)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["-created_at", "-pk"]


class StripeWebhookEvent(models.Model):
    """Event IDs persist for replay safety; never store raw payment payloads."""

    event_id = models.CharField(max_length=255, unique=True)
    event_type = models.CharField(max_length=100)
    processed_at = models.DateTimeField(default=timezone.now)
