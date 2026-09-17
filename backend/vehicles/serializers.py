from rest_framework import serializers

from .models import Vehicle


class VehicleSerializer(serializers.ModelSerializer):
    class Meta:
        model = Vehicle
        fields = (
            'id',
            'registration_number',
            'make',
            'model',
            'year',
            'vehicle_type',
            'fuel_type',
            'is_active',
            'created_at',
            'updated_at',
        )
        read_only_fields = (
            'id',
            'created_at',
            'updated_at',
        )

    def validate_registration_number(self, value):
        normalized_value = ' '.join(
            value.strip().upper().split()
        )

        existing_vehicles = Vehicle.objects.filter(
            registration_number__iexact=normalized_value
        )

        if self.instance is not None:
            existing_vehicles = existing_vehicles.exclude(
                pk=self.instance.pk
            )

        if existing_vehicles.exists():
            raise serializers.ValidationError(
                'A vehicle with this registration number already exists.'
            )

        return normalized_value