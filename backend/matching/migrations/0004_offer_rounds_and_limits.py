from datetime import timedelta

import django.core.validators
from django.db import migrations, models
from django.utils import timezone


def initialize_pending_deadlines(apps, schema_editor):
    ProviderMatch = apps.get_model("matching", "ProviderMatch")

    ProviderMatch.objects.using(schema_editor.connection.alias).filter(
        response_status="pending",
        service_request__assistance_type__isnull=False,
        expires_at__isnull=True,
    ).update(expires_at=timezone.now() + timedelta(minutes=5))


class Migration(migrations.Migration):
    dependencies = [
        ("matching", "0003_alter_providermatch_options"),
        ("service_requests", "0007_matching_retry_state"),
    ]

    operations = [
        migrations.AddField(
            model_name="providermatch",
            name="matching_round",
            field=models.PositiveIntegerField(
                default=1,
                validators=[django.core.validators.MinValueValidator(1)],
            ),
        ),
        migrations.AddField(
            model_name="providermatch",
            name="offer_number",
            field=models.PositiveSmallIntegerField(
                default=1,
                validators=[
                    django.core.validators.MinValueValidator(1),
                    django.core.validators.MaxValueValidator(2),
                ],
            ),
        ),
        migrations.AddField(
            model_name="providermatch",
            name="expires_at",
            field=models.DateTimeField(
                blank=True,
                null=True,
                default=None,
            ),
        ),
        migrations.AlterField(
            model_name="providermatch",
            name="response_status",
            field=models.CharField(
                choices=[
                    ("pending", "Pending"),
                    ("accepted", "Accepted"),
                    ("rejected", "Rejected"),
                    ("closed", "Closed"),
                    ("expired", "Expired"),
                ],
                default="pending",
                max_length=20,
            ),
        ),
        migrations.RemoveConstraint(
            model_name="providermatch",
            name="unique_provider_match_per_request",
        ),
        migrations.AddConstraint(
            model_name="providermatch",
            constraint=models.UniqueConstraint(
                fields=[
                    "service_request",
                    "provider_profile",
                    "matching_round",
                ],
                name="unique_provider_match_round",
            ),
        ),
        migrations.AddConstraint(
            model_name="providermatch",
            constraint=models.UniqueConstraint(
                fields=[
                    "service_request",
                    "provider_profile",
                    "offer_number",
                ],
                name="unique_provider_offer_number",
            ),
        ),
        migrations.AddConstraint(
            model_name="providermatch",
            constraint=models.CheckConstraint(
                condition=models.Q(offer_number__in=[1, 2]),
                name="provider_offer_number_valid",
            ),
        ),
        migrations.RunPython(initialize_pending_deadlines),
    ]
