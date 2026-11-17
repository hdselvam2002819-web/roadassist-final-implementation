"""Add explicit make declarations without inventing historical compatibility."""

from django.db import migrations, models


def reset_unreviewed_operational_flags(apps, schema_editor):
    alias = schema_editor.connection.alias
    Capability = apps.get_model("providers", "ProviderCapability")
    Profile = apps.get_model("providers", "ProviderProfile")
    Capability.objects.using(alias).filter(
        can_handle_emergency=True,
    ).update(can_handle_emergency=False)
    Profile.objects.using(alias).filter(
        is_available=True,
    ).update(is_available=False)


class Migration(migrations.Migration):
    dependencies = [
        ("providers", "0004_providerprofile_location_label"),
    ]

    operations = [
        migrations.AddField(
            model_name="providercapability",
            name="supported_makes",
            field=models.JSONField(default=list, blank=True),
        ),
        migrations.AddField(
            model_name="providercapability",
            name="supports_all_makes",
            field=models.BooleanField(default=False),
        ),
        migrations.AddField(
            model_name="providercapability",
            name="declaration_key",
            field=models.CharField(
                max_length=64,
                null=True,
                blank=True,
                default=None,
                editable=False,
            ),
        ),
        migrations.AddConstraint(
            model_name="providercapability",
            constraint=models.UniqueConstraint(
                fields=("provider_profile", "declaration_key"),
                name="unique_provider_declaration",
            ),
        ),
        migrations.RunPython(
            reset_unreviewed_operational_flags,
            reverse_code=migrations.RunPython.noop,
        ),
    ]
