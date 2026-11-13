from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [
        ("service_requests", "0003_alter_requeststatushistory_options"),
    ]

    operations = [
        migrations.AddField(
            model_name="servicerequest",
            name="assistance_type",
            field=models.CharField(
                max_length=16,
                choices=[
                    ("assessment", "Assessment"),
                    ("recovery", "Recovery / towing"),
                ],
                null=True,
                blank=True,
                default=None,
                help_text="NULL is reserved for pre-cutover requests.",
            ),
        ),
    ]
