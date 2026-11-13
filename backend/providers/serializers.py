from decimal import Decimal

from django.core.exceptions import ValidationError as DjangoValidationError
from rest_framework import serializers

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
            "service_radius_km",
            "description",
            "is_available",
            "is_verified",
            "is_active",
            "created_at",
            "updated_at",
        )
        read_only_fields = (
            "id",
            "user",
            "provider_type_display",
            "latitude",
            "longitude",
            "is_available",
            "is_verified",
            "is_active",
            "created_at",
            "updated_at",
        )

    def create(self, validated_data):
        instance = ProviderProfile(**validated_data)
        run_model_validation(instance)
        instance.save()
        return instance

    def update(self, instance, validated_data):
        for field, value in validated_data.items():
            setattr(instance, field, value)

        run_model_validation(instance)
        instance.save()
        return instance


class ProviderAvailabilitySerializer(serializers.ModelSerializer):
    is_available = serializers.BooleanField(required=True)

    class Meta:
        model = ProviderProfile
        fields = ("is_available",)

    def update(self, instance, validated_data):
        instance.is_available = validated_data["is_available"]
        run_model_validation(instance)
        instance.save(
            update_fields=[
                "is_available",
                "updated_at",
            ]
        )
        return instance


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

    class Meta:
        model = ProviderProfile
        fields = (
            "latitude",
            "longitude",
        )

    def update(self, instance, validated_data):
        instance.latitude = validated_data["latitude"]
        instance.longitude = validated_data["longitude"]

        run_model_validation(instance)
        instance.save(
            update_fields=[
                "latitude",
                "longitude",
                "updated_at",
            ]
        )
        return instance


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
            ],
        ),
        required=False,
        allow_empty=True,
        max_length=4,
    )
    assistance_types = serializers.ListField(
        child=serializers.ChoiceField(
            choices=AssistanceType.choices,
        ),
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

    def validate(self, attrs):
        request = self.context["request"]

        if self.instance is not None:
            provider_profile = self.instance.provider_profile
            current_issue_category = self.instance.issue_category
            current_fault_area = self.instance.fault_area
            current_vehicle_type = self.instance.vehicle_type
            current_is_active = self.instance.is_active
        else:
            try:
                provider_profile = request.user.provider_profile
            except ProviderProfile.DoesNotExist:
                raise serializers.ValidationError(
                    {
                        "detail": (
                            "Create a ProviderProfile before adding "
                            "provider capabilities."
                        ),
                    }
                )

            current_issue_category = None
            current_fault_area = None
            current_vehicle_type = None
            current_is_active = True

        issue_category = attrs.get(
            "issue_category",
            current_issue_category,
        )
        fault_area = attrs.get(
            "fault_area",
            current_fault_area,
        )
        vehicle_type = attrs.get(
            "vehicle_type",
            current_vehicle_type,
        )
        is_active = attrs.get(
            "is_active",
            current_is_active,
        )

        errors = {}

        if issue_category is not None and not issue_category.is_active:
            errors["issue_category"] = "The selected issue category is inactive."

        if fault_area is not None:
            if not fault_area.is_active:
                errors["fault_area"] = "The selected fault area is inactive."
            elif (
                issue_category is not None
                and fault_area.issue_category_id != issue_category.id
            ):
                errors["fault_area"] = (
                    "The selected fault area must belong to the "
                    "selected issue category."
                )

        if is_active and issue_category is not None:
            duplicate_query = ProviderCapability.objects.filter(
                provider_profile=provider_profile,
                issue_category=issue_category,
                vehicle_type=vehicle_type,
                is_active=True,
            )

            if fault_area is None:
                duplicate_query = duplicate_query.filter(fault_area__isnull=True)
            else:
                duplicate_query = duplicate_query.filter(fault_area=fault_area)

            if self.instance is not None:
                duplicate_query = duplicate_query.exclude(pk=self.instance.pk)

            if duplicate_query.exists():
                errors["detail"] = (
                    "An active capability with the same issue "
                    "category, fault area, and vehicle type "
                    "already exists."
                )

        if errors:
            raise serializers.ValidationError(errors)

        return attrs

    def create(self, validated_data):
        instance = ProviderCapability(**validated_data)
        run_model_validation(instance)
        instance.save()
        return instance

    def update(self, instance, validated_data):
        for field, value in validated_data.items():
            setattr(instance, field, value)

        run_model_validation(instance)
        instance.save()
        return instance
