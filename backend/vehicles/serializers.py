from django.contrib.auth import get_user_model
from django.db import transaction
from rest_framework import serializers

from service_requests.models import ServiceRequest
from service_requests.services import ACTIVE_BLOCKING_STATUSES

from .models import Vehicle


class VehicleSerializer(serializers.ModelSerializer):
    class Meta:
        model = Vehicle
        fields = (
            "id",
            "registration_number",
            "make",
            "model",
            "year",
            "vehicle_type",
            "fuel_type",
            "is_active",
            "created_at",
            "updated_at",
        )
        read_only_fields = (
            "id",
            "created_at",
            "updated_at",
        )

    def validate_registration_number(self, value):
        normalized_value = " ".join(value.strip().upper().split())

        existing_vehicles = Vehicle.objects.filter(
            registration_number__iexact=normalized_value
        )

        if self.instance is not None:
            existing_vehicles = existing_vehicles.exclude(pk=self.instance.pk)

        if existing_vehicles.exists():
            raise serializers.ValidationError(
                "A vehicle with this registration number already exists."
            )

        return normalized_value

    def update(self, instance, validated_data):
        User = get_user_model()

        with transaction.atomic():
            # Same initial owner lock used by request creation.
            User.objects.select_for_update().get(pk=instance.driver_id)

            current = Vehicle.objects.select_for_update().get(
                pk=instance.pk,
                driver_id=instance.driver_id,
            )

            protected_fields = (
                "registration_number",
                "make",
                "model",
                "year",
                "vehicle_type",
                "fuel_type",
            )
            changed = [
                field
                for field in protected_fields
                if field in validated_data
                and validated_data[field] != getattr(current, field)
            ]

            if (
                changed
                and ServiceRequest.objects.filter(
                    vehicle_id=current.pk,
                    status__in=ACTIVE_BLOCKING_STATUSES,
                ).exists()
            ):
                raise serializers.ValidationError(
                    {
                        field: (
                            "Complete or cancel active roadside assistance "
                            "before changing vehicle details."
                        )
                        for field in changed
                    }
                )

            return super().update(current, validated_data)
