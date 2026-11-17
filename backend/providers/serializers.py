from decimal import Decimal

from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import transaction
from rest_framework import serializers

from vehicles.makes import MAKE_CHOICES, normalize_makes
from .services import (
    garage_readiness,
    reconcile_availability,
    save_capability,
    set_availability,
)

from .models import ProviderCapability, ProviderProfile
from vehicles.models import Vehicle
from service_requests.safety import AssistanceType


def run_model_validation(instance):
    try:
        instance.full_clean()
    except DjangoValidationError as error:
        if hasattr(error, "message_dict"):
            raise serializers.ValidationError(error.message_dict)

        raise serializers.ValidationError(
            {
                "detail": error.messages,
            }
        )


class ProviderUserSummarySerializer(serializers.Serializer):
    id = serializers.IntegerField(read_only=True)
    username = serializers.CharField(read_only=True)
    email = serializers.EmailField(read_only=True)
    role = serializers.CharField(read_only=True)
    profile_image = serializers.ImageField(
        read_only=True,
        use_url=True,
    )


class ProviderProfileSerializer(serializers.ModelSerializer):
    user = ProviderUserSummarySerializer(read_only=True)
    provider_type_display = serializers.CharField(
        source="get_provider_type_display",
        read_only=True,
    )

    readiness = serializers.SerializerMethodField()

    def get_readiness(self, obj):
        return garage_readiness(obj)

    def validate_provider_type(self, value):
        if value != ProviderProfile.ProviderType.GARAGE:
            raise serializers.ValidationError(
                "Only Garage setup is supported by this prototype."
            )
        return value

    class Meta:
        model = ProviderProfile
        fields = (
            "id",
            "user",
            "provider_type",
            "provider_type_display",
            "business_name",
            "contact_number",
            "address",
            "city_or_area",
            "latitude",
            "longitude",
            "location_label",
            "service_radius_km",
            "description",
            "is_available",
            "is_verified",
            "is_active",
            "readiness",
            "created_at",
            "updated_at",
        )
        read_only_fields = (
            "id",
            "user",
            "provider_type_display",
            "latitude",
            "longitude",
            "location_label",  # Only the dedicated location endpoint may set it.
            "is_available",
            "is_verified",
            "is_active",
            "readiness",
            "created_at",
            "updated_at",
        )

    def create(self, validated_data):
        instance = ProviderProfile(**validated_data)
        run_model_validation(instance)
        instance.save()
        return instance

    def update(self, instance, validated_data):
        # Lock the profile before evaluating approval invalidation/readiness.
        with transaction.atomic():
            current = (
                ProviderProfile.objects.select_for_update()
                .select_related("user")
                .get(pk=instance.pk, user_id=instance.user_id)
            )
            material_fields = (
                "provider_type",
                "business_name",
                "contact_number",
                "address",
                "city_or_area",
                "service_radius_km",
            )
            material_change = any(
                field in validated_data
                and getattr(current, field) != validated_data[field]
                for field in material_fields
            )
            for field, value in validated_data.items():
                setattr(current, field, value)
            if material_change:
                current.is_verified = False
                current.is_available = False
            run_model_validation(current)
            reconcile_availability(current)
            current.save()
            return current


class ProviderAvailabilitySerializer(serializers.ModelSerializer):
    is_available = serializers.BooleanField(required=True)

    class Meta:
        model = ProviderProfile
        fields = ("is_available",)

    def update(self, instance, validated_data):
        return set_availability(instance.pk, validated_data["is_available"])


class ProviderLocationSerializer(serializers.ModelSerializer):
    latitude = serializers.DecimalField(
        max_digits=9,
        decimal_places=6,
        min_value=Decimal("-90"),
        max_value=Decimal("90"),
        required=True,
        allow_null=False,
    )
    longitude = serializers.DecimalField(
        max_digits=9,
        decimal_places=6,
        min_value=Decimal("-180"),
        max_value=Decimal("180"),
        required=True,
        allow_null=False,
    )
    location_label = serializers.CharField(
        max_length=200,
        required=False,
        allow_blank=True,
        trim_whitespace=True,
    )

    class Meta:
        model = ProviderProfile
        fields = (
            "latitude",
            "longitude",
            "location_label",
        )

    def update(self, instance, validated_data):
        with transaction.atomic():
            current = (
                ProviderProfile.objects.select_for_update()
                .select_related("user")
                .get(pk=instance.pk, user_id=instance.user_id)
            )
            pin_changed = (
                current.latitude != validated_data["latitude"]
                or current.longitude != validated_data["longitude"]
            )
            current.latitude = validated_data["latitude"]
            current.longitude = validated_data["longitude"]
            # Drop a stale landmark if the user picks a new pin without label.
            current.location_label = validated_data.get("location_label", "")
            if pin_changed:
                current.is_verified = False
                current.is_available = False
            run_model_validation(current)
            reconcile_availability(current)
            current.save(
                update_fields=[
                    "latitude",
                    "longitude",
                    "location_label",
                    "is_verified",
                    "is_available",
                    "updated_at",
                ]
            )
            return current


class ProviderCapabilitySerializer(serializers.ModelSerializer):
    issue_category_name = serializers.CharField(
        source="issue_category.name",
        read_only=True,
    )
    fault_area_name = serializers.CharField(
        source="fault_area.name",
        read_only=True,
        allow_null=True,
    )
    vehicle_type_display = serializers.CharField(
        source="get_vehicle_type_display",
        read_only=True,
    )
    supported_fuel_types = serializers.ListField(
        child=serializers.ChoiceField(
            choices=[
                (value, label)
                for value, label in Vehicle.FuelType.choices
                if value != Vehicle.FuelType.OTHER
            ]
        ),
        required=False,
        allow_empty=True,
        max_length=4,
    )
    supported_makes = serializers.ListField(
        child=serializers.CharField(max_length=50),
        required=False,
        allow_empty=True,
        max_length=len(MAKE_CHOICES),
    )
    supports_all_makes = serializers.BooleanField(required=False)
    assistance_types = serializers.ListField(
        child=serializers.ChoiceField(choices=AssistanceType.choices),
        required=False,
        allow_empty=True,
        max_length=2,
    )

    class Meta:
        model = ProviderCapability
        fields = (
            "id",
            "issue_category",
            "issue_category_name",
            "fault_area",
            "fault_area_name",
            "vehicle_type",
            "vehicle_type_display",
            "notes",
            "supported_fuel_types",
            "supported_makes",
            "supports_all_makes",
            "assistance_types",
            "can_handle_emergency",
            "is_active",
            "created_at",
            "updated_at",
        )
        read_only_fields = (
            "id",
            "issue_category_name",
            "fault_area_name",
            "vehicle_type_display",
            "created_at",
            "updated_at",
        )

    def to_internal_value(self, data):
        if not isinstance(data, dict):
            raise serializers.ValidationError({"detail": "Supply a JSON object."})
        allowed = {
            field_name
            for field_name, field in self.fields.items()
            if not field.read_only
        }
        if any(key not in allowed for key in data):
            raise serializers.ValidationError(
                {"detail": "Unsupported capability fields were supplied."}
            )
        return super().to_internal_value(data)

    def validate(self, attrs):
        if attrs.get("can_handle_emergency"):
            raise serializers.ValidationError(
                {
                    "can_handle_emergency": "Emergency-specific capability is unavailable."
                }
            )
        if "supported_makes" in attrs:
            try:
                attrs["supported_makes"] = normalize_makes(attrs["supported_makes"])
            except ValueError as error:
                raise serializers.ValidationError(
                    {"supported_makes": str(error)}
                ) from None
        all_makes = attrs.get(
            "supports_all_makes",
            self.instance.supports_all_makes if self.instance else False,
        )
        makes = attrs.get(
            "supported_makes",
            self.instance.supported_makes if self.instance else [],
        )
        if all_makes and makes:
            raise serializers.ValidationError(
                {"supported_makes": "Select All makes or individual makes, not both."}
            )
        return attrs

    def create(self, validated_data):
        profile = validated_data.pop("provider_profile")
        return save_capability(profile.pk, validated_data)

    def update(self, instance, validated_data):
        return save_capability(
            instance.provider_profile_id,
            validated_data,
            capability_id=instance.pk,
        )


class ProviderCapabilityBatchSerializer(serializers.Serializer):
    issue_category_ids = serializers.ListField(
        child=serializers.IntegerField(min_value=1),
        allow_empty=False,
        max_length=50,
    )
    vehicle_type = serializers.ChoiceField(choices=Vehicle.VehicleType.choices)
    supported_makes = serializers.ListField(
        child=serializers.CharField(max_length=50),
        allow_empty=True,
        default=list,
        max_length=len(MAKE_CHOICES),
    )
    supports_all_makes = serializers.BooleanField(default=False)
    supported_fuel_types = serializers.ListField(
        child=serializers.ChoiceField(
            choices=[
                choice
                for choice in Vehicle.FuelType.choices
                if choice[0] != Vehicle.FuelType.OTHER
            ]
        ),
        allow_empty=False,
        max_length=4,
    )
    # Current UI declares ordinary assessment; advanced recovery is not
    # implicitly included merely by removing the old service selector.
    assistance_types = serializers.ListField(
        child=serializers.ChoiceField(choices=AssistanceType.choices),
        allow_empty=False,
        max_length=2,
        default=lambda: [AssistanceType.ASSESSMENT],
    )
    notes = serializers.CharField(
        required=False,
        allow_blank=True,
        max_length=2000,
    )

    def to_internal_value(self, data):
        if not isinstance(data, dict):
            raise serializers.ValidationError({"detail": "Supply a JSON object."})
        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {"detail": "Unsupported batch fields were supplied."}
            )
        return super().to_internal_value(data)

    def validate(self, attrs):
        category_ids = attrs["issue_category_ids"]
        fuels = attrs["supported_fuel_types"]
        services = attrs["assistance_types"]
        if len(category_ids) != len(set(category_ids)):
            raise serializers.ValidationError(
                {"issue_category_ids": "Duplicate categories are not allowed."}
            )
        if len(fuels) != len(set(fuels)):
            raise serializers.ValidationError(
                {"supported_fuel_types": "Duplicate fuels are not allowed."}
            )
        if len(services) != len(set(services)):
            raise serializers.ValidationError(
                {"assistance_types": "Duplicate services are not allowed."}
            )
        try:
            attrs["supported_makes"] = normalize_makes(attrs["supported_makes"])
        except ValueError as error:
            raise serializers.ValidationError({"supported_makes": str(error)}) from None
        if attrs["supports_all_makes"]:
            if attrs["supported_makes"]:
                raise serializers.ValidationError(
                    {"supported_makes": "Do not combine All makes with a list."}
                )
        elif not attrs["supported_makes"]:
            raise serializers.ValidationError(
                {"supported_makes": "Select supported makes or All makes."}
            )
        return attrs
