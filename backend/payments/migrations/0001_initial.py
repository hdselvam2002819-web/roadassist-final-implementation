import django.db.models.deletion
import django.utils.timezone
import uuid
from django.db import migrations, models
from django.db.models import Q


class Migration(migrations.Migration):
    initial = True
    dependencies = [
        ("service_requests", "0007_matching_retry_state"),
    ]
    operations = [
        migrations.CreateModel(
            name="PaymentRecord",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("amount_minor", models.PositiveBigIntegerField()),
                ("currency", models.CharField(default="LKR", max_length=3)),
                ("service_charge_revision", models.PositiveIntegerField()),
                ("status", models.CharField(choices=[("pending", "Pending payment"), ("paid", "Paid (Stripe test mode)"), ("no_charge", "No payment required")], default="pending", max_length=16)),
                ("paid_at", models.DateTimeField(blank=True, null=True)),
                ("stripe_payment_intent_id", models.CharField(blank=True, max_length=255, null=True, unique=True)),
                ("created_at", models.DateTimeField(default=django.utils.timezone.now)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                ("service_request", models.OneToOneField(on_delete=django.db.models.deletion.PROTECT, related_name="payment_record", to="service_requests.servicerequest")),
            ],
        ),
        migrations.CreateModel(
            name="PaymentAttempt",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("attempt_key", models.UUIDField(default=uuid.uuid4, editable=False, unique=True)),
                ("status", models.CharField(choices=[("preparing", "Creating Checkout"), ("open", "Checkout open"), ("paid", "Paid"), ("expired", "Expired"), ("failed", "Failed")], default="preparing", max_length=12)),
                ("stripe_session_id", models.CharField(blank=True, max_length=255, null=True, unique=True)),
                ("checkout_url", models.URLField(blank=True, max_length=2048)),
                ("expires_at", models.DateTimeField(blank=True, null=True)),
                ("created_at", models.DateTimeField(default=django.utils.timezone.now)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                ("payment", models.ForeignKey(on_delete=django.db.models.deletion.PROTECT, related_name="attempts", to="payments.paymentrecord")),
            ],
            options={"ordering": ["-created_at", "-pk"]},
        ),
        migrations.CreateModel(
            name="StripeWebhookEvent",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("event_id", models.CharField(max_length=255, unique=True)),
                ("event_type", models.CharField(max_length=100)),
                ("processed_at", models.DateTimeField(default=django.utils.timezone.now)),
            ],
        ),
        migrations.AddConstraint(
            model_name="paymentrecord",
            constraint=models.CheckConstraint(
                condition=(
                    Q(status="no_charge", amount_minor=0, paid_at__isnull=True)
                    | Q(status="pending", amount_minor__gt=0, paid_at__isnull=True)
                    | Q(status="paid", amount_minor__gt=0, paid_at__isnull=False)
                ),
                name="payment_record_state_consistent",
            ),
        ),
    ]
