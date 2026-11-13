from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [
        ("providers", "0002_alter_providercapability_options"),
    ]

    operations = [
        migrations.AddField(
            model_name="providercapability",
            name="supported_fuel_types",
            field=models.JSONField(
                default=list,
                blank=True,
                help_text=(
                    "Explicit supported fuels for this capability; "
                    "empty means unrecorded."
                ),
            ),
        ),
        migrations.AddField(
            model_name="providercapability",
            name="assistance_types",
            field=models.JSONField(
                default=list,
                blank=True,
                help_text=(
                    "Explicit assessment/recovery services; " "empty means unrecorded."
                ),
            ),
        ),
    ]
