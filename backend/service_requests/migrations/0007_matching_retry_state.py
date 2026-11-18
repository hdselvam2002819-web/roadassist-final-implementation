import django.core.validators
from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [
        ("service_requests", "0006_provider_service_charge"),
    ]

    operations = [
        migrations.AddField(
            model_name="servicerequest",
            name="matching_revision",
            field=models.PositiveIntegerField(
                default=1,
                validators=[django.core.validators.MinValueValidator(1)],
            ),
        ),
        migrations.AddField(
            model_name="servicerequest",
            name="last_matching_attempt_at",
            field=models.DateTimeField(
                blank=True,
                null=True,
                default=None,
            ),
        ),
    ]
