from decimal import Decimal
import re
from urllib.parse import urlsplit

from rest_framework import serializers

from diagnostics.models import IssueReport
from providers.models import ProviderProfile
from vehicles.models import Vehicle

from matching.models import ProviderMatch
from matching.offer_policy import matching_state

from .models import (
    RequestStatusHistory,
    ServiceRequest,
    UrgencyLevel,
)

from collections.abc import Mapping

from .safety import AssistanceType


def _mechanic_data(obj, *, driver_view):
    """Expose private mechanic details only via request-owner/assigned-garage APIs."""
    if not obj.accepted_provider_id or not obj.assigned_mechanic_name:
        return None
    return {
        "name": obj.assigned_mechanic_name,
        "phone": obj.assigned_mechanic_phone,
        # Driver tracking begins only when travel has actually started.
        # Mechanic contact remains available on accepted/arrived jobs.
        "live_location_url": (
            obj.assigned_mechanic_location_url
            if obj.status != ServiceRequest.Status.COMPLETED
            and (not driver_view or obj.status == ServiceRequest.Status.ON_THE_WAY)
            else None
        ),
    }


class AssignedMechanicWriteSerializer(serializers.Serializer):
    name = serializers.CharField(min_length=2, max_length=120, trim_whitespace=True)
    phone = serializers.CharField(min_length=8, max_length=25, trim_whitespace=True)
    live_location_url = serializers.URLField(max_length=2048)
    consent_confirmed = serializers.BooleanField(required=True)

    def to_internal_value(self, data):
        if not isinstance(data, Mapping) or set(data) != set(self.fields):
            raise serializers.ValidationError(
                {"detail": "Supply name, phone, live_location_url and consent_confirmed."}
            )
        return super().to_internal_value(data)

    def validate_phone(self, value):
        if not re.fullmatch(r"\+?[0-9][0-9 ()-]{7,24}", value):
            raise serializers.ValidationError("Enter a valid mechanic contact number.")
        return value

    def validate_live_location_url(self, value):
        parts = urlsplit(value)
        hosts = {
            "maps.app.goo.gl",
            "maps.google.com",
            "www.google.com",
            "google.com",
        }
        try:
            has_custom_port = parts.port is not None
        except ValueError:
            has_custom_port = True
        if (
            parts.scheme.lower() != "https"
            or (parts.hostname or "").lower() not in hosts
            or parts.username is not None
            or parts.password is not None
            or has_custom_port
            or not parts.path.strip("/")
        ):
            raise serializers.ValidationError(
                "Paste an HTTPS Google Maps sharing link."
            )
        # A correct URL format is not proof that Google Maps is actively
        # sharing live location: driver call/status fallback is always retained.
        return value

    def validate_consent_confirmed(self, value):
        if value is not True:
            raise serializers.ValidationError(
                "Confirm that the mechanic agreed to share these details."
            )
        return value


class MatchingRetrySerializer(serializers.Serializer):
    expected_revision = serializers.IntegerField(min_value=1)

    def to_internal_value(self, data):
        if (
            not isinstance(data, Mapping)
            or set(data) != {"expected_revision"}
            or type(data.get("expected_revision")) is not int
        ):
            raise serializers.ValidationError(
                {"detail": ("Supply only an integer expected_revision.")}
            )

        return super().to_internal_value(data)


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
    """Provider-safe read-only view of the SAVED preliminary evaluation."""

    assessment_mode = serializers.SerializerMethodField()
    preliminary_assessment = serializers.SerializerMethodField()

    @staticmethod
    def _assessment_mode(obj):
        snapshot = obj.diagnostic_snapshot
        if not isinstance(snapshot, dict):
            return "unrecorded"

        if (
            snapshot.get("snapshot_schema_version") != 1
            or snapshot.get("request_format_version") != 1
        ):
            return "unrecorded"

        if snapshot.get("troubleshooting_mode") == "skipped":
            return "skipped"

        primary = snapshot.get("primary_decision")
        outcome = primary.get("outcome") if isinstance(primary, dict) else None
        questionnaire_version = snapshot.get("questionnaire_version")
        if (
            isinstance(questionnaire_version, str)
            and questionnaire_version.strip()
            and isinstance(snapshot.get("answers"), dict)
            and isinstance(outcome, str)
            and outcome.strip()
        ):
            return "structured"

        return "unrecorded"

    def get_assessment_mode(self, obj):
        return self._assessment_mode(obj)

    def get_preliminary_assessment(self, obj):
        if self._assessment_mode(obj) != "structured":
            return None
        return obj.diagnostic_snapshot["primary_decision"]["outcome"].strip()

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
            "assessment_mode",
            "preliminary_assessment",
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
            "address",
            "city_or_area",
            "latitude",
            "longitude",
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
    display_name = serializers.SerializerMethodField()
    phone_number = serializers.CharField(read_only=True)
    # This serializer is used for accepted/assigned garage jobs only.
    # Incoming offers intentionally use a different serializer and do not
    # disclose the Driver's account or photo before acceptance.
    profile_image = serializers.ImageField(read_only=True, use_url=True)

    def get_display_name(self, obj):
        return obj.get_full_name().strip() or obj.username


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
    assigned_mechanic = serializers.SerializerMethodField()

    def get_assigned_mechanic(self, obj):
        return _mechanic_data(obj, driver_view=True)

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
    payment_status = serializers.SerializerMethodField()
    matching = serializers.SerializerMethodField()
    final_service_charge = serializers.DecimalField(
        max_digits=10,
        decimal_places=2,
        allow_null=True,
        read_only=True,
        coerce_to_string=True,
    )
    service_charge_currency = serializers.CharField(
        read_only=True,
        allow_null=True,
    )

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
            "assigned_mechanic",
            "status",
            "status_display",
            "accepted_provider",
            "payment_eligible",
            "payment_status",
            "final_service_charge",
            "service_charge_currency",
            "service_charge_revision",
            "work_summary",
            "requested_at",
            "accepted_at",
            "completed_at",
            "cancelled_at",
            "created_at",
            "updated_at",
            "status_history",
            "matching",
        )
        read_only_fields = fields

    def get_payment_eligible(self, obj):
        return bool(
            obj.status == ServiceRequest.Status.COMPLETED
            and obj.accepted_provider_id is not None
            and obj.final_service_charge is not None
            and obj.final_service_charge > 0
            and self.get_payment_status(obj) == "pending"
        )

    def get_payment_status(self, obj):
        from payments.services import payment_status_for_request

        return payment_status_for_request(obj)

    def get_matching(self, obj):
        return matching_state(obj)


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
            "urgency_level",
            "assistance_type",
            "capability_scope",
            "urgency_level_display",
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
    assigned_mechanic = serializers.SerializerMethodField()

    def get_assigned_mechanic(self, obj):
        return _mechanic_data(obj, driver_view=False)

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
    payment_status = serializers.SerializerMethodField()
    final_service_charge = serializers.DecimalField(
        max_digits=10,
        decimal_places=2,
        allow_null=True,
        read_only=True,
        coerce_to_string=True,
    )
    service_charge_currency = serializers.CharField(
        read_only=True,
        allow_null=True,
    )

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
            "breakdown_place_label",
            "breakdown_latitude",
            "breakdown_longitude",
            "urgency_level",
            "assistance_type",
            "capability_scope",
            "urgency_level_display",
            "driver_notes",
            "provider_notes",
            "assigned_mechanic",
            "status",
            "status_display",
            "payment_eligible",
            "payment_status",
            "final_service_charge",
            "service_charge_currency",
            "service_charge_revision",
            "work_summary",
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
            and obj.final_service_charge is not None
            and obj.final_service_charge > 0
            and self.get_payment_status(obj) == "pending"
        )

    def get_payment_status(self, obj):
        from payments.services import payment_status_for_request

        return payment_status_for_request(obj)


class ProviderStatusUpdateSerializer(serializers.Serializer):
    status = serializers.ChoiceField(
        choices=(
            (ServiceRequest.Status.ON_THE_WAY, "On the way"),
            (ServiceRequest.Status.ARRIVED, "Arrived"),
            (ServiceRequest.Status.IN_PROGRESS, "In progress"),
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
    final_service_charge = serializers.DecimalField(
        max_digits=10,
        decimal_places=2,
        min_value=Decimal("0.00"),
        required=False,
    )
    work_summary = serializers.CharField(
        required=False,
        allow_blank=False,
        max_length=2000,
        trim_whitespace=True,
    )

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError({"detail": "Supply an object."})
        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {"detail": "Unsupported status-update fields were supplied."}
            )
        if "final_service_charge" in data and not isinstance(
            data["final_service_charge"], str
        ):
            raise serializers.ValidationError(
                {"final_service_charge": "Supply the LKR amount as a decimal string."}
            )
        return super().to_internal_value(data)

    def validate(self, attrs):
        finishing = (
            attrs["status"] == ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION
        )
        if finishing:
            errors = {}
            if "final_service_charge" not in attrs:
                errors["final_service_charge"] = (
                    "Enter the final service charge in LKR."
                )
            if "work_summary" not in attrs:
                errors["work_summary"] = "Describe the work completed."
            if errors:
                raise serializers.ValidationError(errors)
        elif "final_service_charge" in attrs or "work_summary" in attrs:
            raise serializers.ValidationError(
                {
                    "detail": (
                        "Final charge and work summary are accepted only "
                        "when marking work finished."
                    )
                }
            )
        return attrs


class DriverCompletionConfirmationSerializer(serializers.Serializer):
    reviewed_service_charge = serializers.DecimalField(
        max_digits=10,
        decimal_places=2,
        min_value=Decimal("0.00"),
        required=False,
    )
    reviewed_service_charge_revision = serializers.IntegerField(
        min_value=1,
        max_value=2147483647,
        required=False,
    )

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError({"detail": "Supply an object."})
        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {"detail": "Unsupported completion fields were supplied."}
            )
        if "reviewed_service_charge" in data and not isinstance(
            data["reviewed_service_charge"], str
        ):
            raise serializers.ValidationError(
                {
                    "reviewed_service_charge": (
                        "Supply the reviewed LKR amount as a decimal string."
                    )
                }
            )
        if (
            "reviewed_service_charge_revision" in data
            and type(data["reviewed_service_charge_revision"]) is not int
        ):
            raise serializers.ValidationError(
                {
                    "reviewed_service_charge_revision": (
                        "Supply an integer charge revision."
                    )
                }
            )
        return super().to_internal_value(data)

    def validate(self, attrs):
        has_amount = "reviewed_service_charge" in attrs
        has_revision = "reviewed_service_charge_revision" in attrs
        if has_amount != has_revision:
            raise serializers.ValidationError(
                {"detail": "Supply both the reviewed charge and its revision."}
            )
        return attrs


class ProviderChargeCorrectionSerializer(serializers.Serializer):
    expected_charge_revision = serializers.IntegerField(
        min_value=1,
        max_value=2147483647,
    )
    final_service_charge = serializers.DecimalField(
        max_digits=10,
        decimal_places=2,
        min_value=Decimal("0.00"),
    )
    reason = serializers.CharField(
        allow_blank=False,
        max_length=500,
        trim_whitespace=True,
    )

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError({"detail": "Supply an object."})
        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {"detail": "Unsupported charge-correction fields were supplied."}
            )
        if (
            "expected_charge_revision" in data
            and type(data["expected_charge_revision"]) is not int
        ):
            raise serializers.ValidationError(
                {"expected_charge_revision": "Supply an integer charge revision."}
            )
        if "final_service_charge" in data and not isinstance(
            data["final_service_charge"], str
        ):
            raise serializers.ValidationError(
                {"final_service_charge": "Supply the LKR amount as a decimal string."}
            )
        if "reason" in data and not isinstance(data["reason"], str):
            raise serializers.ValidationError(
                {"reason": "Supply a correction reason as text."}
            )
        return super().to_internal_value(data)
