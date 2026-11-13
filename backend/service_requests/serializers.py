from decimal import Decimal

from rest_framework import serializers

from diagnostics.models import IssueReport
from providers.models import ProviderProfile
from vehicles.models import Vehicle

from matching.models import ProviderMatch

from .models import (
    RequestStatusHistory,
    ServiceRequest,
    UrgencyLevel,
)

from collections.abc import Mapping

from .safety import AssistanceType


class ServiceRequestCreateSerializer(serializers.Serializer):
    issue_report_id = serializers.IntegerField(min_value=1)
    breakdown_address = serializers.CharField(
        required=False,
        allow_blank=True,
        default="",
        trim_whitespace=True,
    )
    breakdown_place_label = serializers.CharField(
        required=False,
        allow_null=True,
        allow_blank=True,
        default=None,
        max_length=500,
        trim_whitespace=True,
    )
    breakdown_latitude = serializers.DecimalField(
        max_digits=9,
        decimal_places=6,
        min_value=Decimal("-90"),
        max_value=Decimal("90"),
        required=True,
    )
    breakdown_longitude = serializers.DecimalField(
        max_digits=9,
        decimal_places=6,
        min_value=Decimal("-180"),
        max_value=Decimal("180"),
        required=True,
    )
    urgency_level = serializers.ChoiceField(
        choices=UrgencyLevel.choices,
        default=UrgencyLevel.MEDIUM,
    )
    assistance_type = serializers.ChoiceField(
        choices=AssistanceType.choices,
        default=AssistanceType.ASSESSMENT,
        allow_null=False,
    )
    driver_notes = serializers.CharField(
        required=False,
        allow_blank=True,
        default="",
        trim_whitespace=True,
    )

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError(
                {
                    "non_field_errors": ["Supply an object."],
                }
            )

        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {
                    "non_field_errors": [
                        "Unsupported assistance request fields were supplied."
                    ],
                }
            )

        label = data.get("breakdown_place_label")
        if label is not None:
            if not isinstance(label, str) or any(
                ord(character) < 32
                or 127 <= ord(character) <= 159
                or character in "\u2028\u2029"
                for character in label
            ):
                raise serializers.ValidationError(
                    {
                        "breakdown_place_label": ["Supply a single-line place label."],
                    }
                )

        return super().to_internal_value(data)

    def validate_breakdown_place_label(self, value):
        return value or None


class VehicleSummarySerializer(serializers.ModelSerializer):
    vehicle_type_display = serializers.CharField(
        source="get_vehicle_type_display",
        read_only=True,
    )
    fuel_type_display = serializers.CharField(
        source="get_fuel_type_display",
        read_only=True,
    )

    class Meta:
        model = Vehicle
        fields = (
            "id",
            "registration_number",
            "make",
            "model",
            "year",
            "vehicle_type",
            "vehicle_type_display",
            "fuel_type",
            "fuel_type_display",
        )
        read_only_fields = fields


class IssueReportSummarySerializer(serializers.ModelSerializer):
    class Meta:
        model = IssueReport
        fields = (
            "id",
            "description",
            "symptoms",
            "troubleshooting_result",
            "recommended_action",
            "safety_warning",
            "severity_level",
            "troubleshooting_status",
            "is_resolved",
            "assistance_requested",
        )
        read_only_fields = fields


class AcceptedProviderSummarySerializer(serializers.ModelSerializer):
    profile_image = serializers.ImageField(
        source="user.profile_image",
        read_only=True,
        use_url=True,
    )
    provider_type_display = serializers.CharField(
        source="get_provider_type_display",
        read_only=True,
    )

    class Meta:
        model = ProviderProfile
        fields = (
            "id",
            "business_name",
            "provider_type",
            "provider_type_display",
            "contact_number",
            "city_or_area",
            "description",
            "profile_image",
        )
        read_only_fields = fields


class SafeActorSummarySerializer(serializers.Serializer):
    id = serializers.IntegerField(read_only=True)
    username = serializers.CharField(read_only=True)
    role = serializers.CharField(read_only=True)


class DriverContactSummarySerializer(serializers.Serializer):
    id = serializers.IntegerField(read_only=True)
    username = serializers.CharField(read_only=True)
    phone_number = serializers.CharField(read_only=True)


class RequestStatusHistorySerializer(serializers.ModelSerializer):
    status_display = serializers.CharField(
        source="get_status_display",
        read_only=True,
    )
    changed_by = SafeActorSummarySerializer(read_only=True)

    class Meta:
        model = RequestStatusHistory
        fields = (
            "id",
            "status",
            "status_display",
            "changed_by",
            "note",
            "created_at",
        )
        read_only_fields = fields


class ServiceRequestSerializer(serializers.ModelSerializer):
    vehicle = VehicleSummarySerializer(read_only=True)
    issue_report = IssueReportSummarySerializer(read_only=True)
    issue_category_name = serializers.CharField(
        source="issue_category.name",
        read_only=True,
    )
    possible_fault_area_name = serializers.CharField(
        source="possible_fault_area.name",
        read_only=True,
        allow_null=True,
    )
    status_display = serializers.CharField(
        source="get_status_display",
        read_only=True,
    )
    urgency_level_display = serializers.CharField(
        source="get_urgency_level_display",
        read_only=True,
    )
    accepted_provider = AcceptedProviderSummarySerializer(
        read_only=True,
    )
    status_history = RequestStatusHistorySerializer(
        many=True,
        read_only=True,
    )
    payment_eligible = serializers.SerializerMethodField()

    class Meta:
        model = ServiceRequest
        fields = (
            "id",
            "issue_report",
            "vehicle",
            "issue_category",
            "issue_category_name",
            "possible_fault_area",
            "possible_fault_area_name",
            "breakdown_address",
            "breakdown_place_label",
            "breakdown_latitude",
            "breakdown_longitude",
            "urgency_level",
            "assistance_type",
            "capability_scope",
            "urgency_level_display",
            "driver_notes",
            "status",
            "status_display",
            "accepted_provider",
            "payment_eligible",
            "requested_at",
            "accepted_at",
            "completed_at",
            "cancelled_at",
            "created_at",
            "updated_at",
            "status_history",
        )
        read_only_fields = fields

    def get_payment_eligible(self, obj):
        return bool(
            obj.status == ServiceRequest.Status.COMPLETED
            and obj.accepted_provider_id is not None
        )


class ProviderIncomingServiceRequestSerializer(serializers.ModelSerializer):
    vehicle = VehicleSummarySerializer(read_only=True)
    issue_report = IssueReportSummarySerializer(read_only=True)
    issue_category_name = serializers.CharField(
        source="issue_category.name",
        read_only=True,
    )
    possible_fault_area_name = serializers.CharField(
        source="possible_fault_area.name",
        read_only=True,
        allow_null=True,
    )
    urgency_level_display = serializers.CharField(
        source="get_urgency_level_display",
        read_only=True,
    )

    class Meta:
        model = ServiceRequest
        fields = (
            "id",
            "vehicle",
            "issue_report",
            "issue_category",
            "issue_category_name",
            "possible_fault_area",
            "possible_fault_area_name",
            "breakdown_address",
            "breakdown_latitude",
            "breakdown_longitude",
            "urgency_level",
            "assistance_type",
            "capability_scope",
            "urgency_level_display",
            "driver_notes",
            "status",
            "requested_at",
        )
        read_only_fields = fields


class ProviderIncomingMatchSerializer(serializers.ModelSerializer):
    service_request = ProviderIncomingServiceRequestSerializer(
        read_only=True,
    )

    class Meta:
        model = ProviderMatch
        fields = (
            "id",
            "service_request",
            "distance_km",
            "match_score",
            "rank",
            "match_reason",
            "response_status",
            "responded_at",
            "created_at",
        )
        read_only_fields = fields


class ProviderAssignedServiceRequestSerializer(serializers.ModelSerializer):
    driver = DriverContactSummarySerializer(read_only=True)
    vehicle = VehicleSummarySerializer(read_only=True)
    issue_report = IssueReportSummarySerializer(read_only=True)
    issue_category_name = serializers.CharField(
        source="issue_category.name",
        read_only=True,
    )
    possible_fault_area_name = serializers.CharField(
        source="possible_fault_area.name",
        read_only=True,
        allow_null=True,
    )
    status_display = serializers.CharField(
        source="get_status_display",
        read_only=True,
    )
    urgency_level_display = serializers.CharField(
        source="get_urgency_level_display",
        read_only=True,
    )
    status_history = RequestStatusHistorySerializer(
        many=True,
        read_only=True,
    )
    payment_eligible = serializers.SerializerMethodField()

    class Meta:
        model = ServiceRequest
        fields = (
            "id",
            "driver",
            "vehicle",
            "issue_report",
            "issue_category",
            "issue_category_name",
            "possible_fault_area",
            "possible_fault_area_name",
            "breakdown_address",
            "breakdown_latitude",
            "breakdown_longitude",
            "urgency_level",
            "assistance_type",
            "capability_scope",
            "urgency_level_display",
            "driver_notes",
            "provider_notes",
            "status",
            "status_display",
            "payment_eligible",
            "requested_at",
            "accepted_at",
            "completed_at",
            "cancelled_at",
            "status_history",
        )
        read_only_fields = fields

    def get_payment_eligible(self, obj):
        return bool(
            obj.status == ServiceRequest.Status.COMPLETED
            and obj.accepted_provider_id is not None
        )


class ProviderStatusUpdateSerializer(serializers.Serializer):
    status = serializers.ChoiceField(
        choices=(
            (
                ServiceRequest.Status.ON_THE_WAY,
                "On the way",
            ),
            (
                ServiceRequest.Status.ARRIVED,
                "Arrived",
            ),
            (
                ServiceRequest.Status.IN_PROGRESS,
                "In progress",
            ),
            (
                ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
                "Awaiting driver confirmation",
            ),
        )
    )
    provider_notes = serializers.CharField(
        required=False,
        allow_blank=True,
        trim_whitespace=True,
    )
