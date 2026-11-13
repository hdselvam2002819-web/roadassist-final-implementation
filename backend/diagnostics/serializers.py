from collections.abc import Mapping
from copy import deepcopy

from rest_framework import serializers
from rest_framework.exceptions import APIException

from vehicles.models import Vehicle
from vehicles.serializers import VehicleSerializer

from .models import FaultArea, IssueCategory, IssueReport
from .services import (
    DiagnosticServiceError,
    update_structured_report_outcome,
)


class IssueCategorySerializer(serializers.ModelSerializer):
    class Meta:
        model = IssueCategory
        fields = (
            "id",
            "name",
            "description",
        )
        read_only_fields = fields


class FaultAreaSerializer(serializers.ModelSerializer):
    issue_category_name = serializers.CharField(
        source="issue_category.name",
        read_only=True,
    )

    class Meta:
        model = FaultArea
        fields = (
            "id",
            "issue_category",
            "issue_category_name",
            "name",
            "description",
        )
        read_only_fields = fields


class _StrictInputSerializer(serializers.Serializer):
    """Reject unknown input fields instead of silently ignoring them."""

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError(
                {
                    "non_field_errors": ["Supply a JSON object."],
                }
            )

        if any(key not in self.fields for key in data):
            raise serializers.ValidationError(
                {
                    "non_field_errors": ["Unexpected fields are not accepted."],
                }
            )

        return super().to_internal_value(data)


class _StrictTextField(serializers.CharField):
    def to_internal_value(self, data):
        if not isinstance(data, str):
            self.fail("invalid")

        if any(0xD800 <= ord(character) <= 0xDFFF for character in data):
            raise serializers.ValidationError("Invalid text encoding.")

        return super().to_internal_value(data)


class _StrictUUIDField(serializers.UUIDField):
    def to_internal_value(self, data):
        if not isinstance(data, str):
            self.fail("invalid")

        return super().to_internal_value(data)


class _StrictIntegerField(serializers.IntegerField):
    def to_internal_value(self, data):
        # JSON booleans and decimal values must not become vehicle IDs.
        if type(data) is not int:
            self.fail("invalid")

        return super().to_internal_value(data)


class _StructuredAnswersField(serializers.Field):
    """
    Validate the stable API-v1 answer envelope.

    Current question membership and applicability are checked later by
    the evaluator, after the idempotent replay lookup.
    """

    def to_internal_value(self, data):
        if not isinstance(data, Mapping):
            raise serializers.ValidationError(
                "Answers must be an object keyed by question ID."
            )

        if len(data) > 50:
            raise serializers.ValidationError("Too many answers were supplied.")

        cleaned = {}

        for question_id, answer in data.items():
            if not isinstance(question_id, str) or not 1 <= len(question_id) <= 64:
                raise serializers.ValidationError("Invalid question ID.")

            if not isinstance(answer, str) or answer not in {"yes", "no", "unsure"}:
                raise serializers.ValidationError("Use yes, no or unsure.")

            cleaned[question_id] = answer

        return cleaned

    def to_representation(self, value):
        return dict(value)


class StructuredIssueCategorySerializer(IssueCategorySerializer):
    class Meta(IssueCategorySerializer.Meta):
        fields = IssueCategorySerializer.Meta.fields + ("code",)
        read_only_fields = fields


class StructuredQuestionsRequestSerializer(_StrictInputSerializer):
    # Query parameters arrive as strings, so use the ordinary integer field.
    vehicle_id = serializers.IntegerField(
        min_value=1,
        max_value=9223372036854775807,
    )
    category_code = _StrictTextField(
        max_length=64,
        trim_whitespace=False,
    )


class StructuredTroubleshootRequestSerializer(_StrictInputSerializer):
    """
    Structural validation only: no database lookups or current-version
    checks here, because existing submissions must remain replayable.
    """

    submission_id = _StrictUUIDField()
    questionnaire_version = _StrictTextField(
        max_length=32,
        trim_whitespace=False,
    )
    vehicle_id = _StrictIntegerField(
        min_value=1,
        max_value=9223372036854775807,
    )
    category_code = _StrictTextField(
        max_length=64,
        trim_whitespace=False,
    )
    answers = _StructuredAnswersField()
    description = _StrictTextField(
        max_length=4000,
        allow_blank=False,
        trim_whitespace=True,
    )
    symptoms = _StrictTextField(
        max_length=4000,
        required=False,
        allow_blank=True,
        default="",
        trim_whitespace=True,
    )


class TroubleshootRequestSerializer(serializers.Serializer):
    vehicle_id = serializers.IntegerField(min_value=1)
    issue_category_id = serializers.IntegerField(min_value=1)
    possible_fault_area_id = serializers.IntegerField(
        min_value=1,
        required=False,
        allow_null=True,
    )
    description = serializers.CharField(
        allow_blank=False,
        trim_whitespace=True,
    )
    symptoms = serializers.CharField(
        required=False,
        allow_blank=True,
        default="",
        trim_whitespace=True,
    )

    def validate(self, attrs):
        request = self.context["request"]
        errors = {}

        try:
            vehicle = Vehicle.objects.get(
                pk=attrs["vehicle_id"],
                driver=request.user,
            )
        except Vehicle.DoesNotExist:
            vehicle = None
            errors["vehicle_id"] = (
                "The selected vehicle is unavailable or does not "
                "belong to the authenticated driver."
            )

        if vehicle is not None and not vehicle.is_active:
            errors["vehicle_id"] = "The selected vehicle is inactive."

        try:
            issue_category = IssueCategory.objects.get(
                pk=attrs["issue_category_id"],
                is_active=True,
            )
        except IssueCategory.DoesNotExist:
            issue_category = None
            errors["issue_category_id"] = (
                "The selected active issue category was not found."
            )

        possible_fault_area = None
        possible_fault_area_id = attrs.get("possible_fault_area_id")

        if possible_fault_area_id is not None:
            try:
                possible_fault_area = FaultArea.objects.get(
                    pk=possible_fault_area_id,
                    is_active=True,
                )
            except FaultArea.DoesNotExist:
                errors["possible_fault_area_id"] = (
                    "The selected active fault area was not found."
                )
            else:
                if (
                    issue_category is not None
                    and possible_fault_area.issue_category_id != issue_category.id
                ):
                    errors["possible_fault_area_id"] = (
                        "The selected fault area does not belong to "
                        "the selected issue category."
                    )

        if errors:
            raise serializers.ValidationError(errors)

        attrs["vehicle"] = vehicle
        attrs["issue_category"] = issue_category
        attrs["possible_fault_area"] = possible_fault_area

        return attrs


class IssueReportSerializer(serializers.ModelSerializer):
    vehicle = VehicleSerializer(read_only=True)
    issue_category = IssueCategorySerializer(read_only=True)
    possible_fault_area = FaultAreaSerializer(read_only=True)
    requires_assistance = serializers.SerializerMethodField()
    assistance_requirements = serializers.SerializerMethodField()

    class Meta:
        model = IssueReport
        fields = (
            "id",
            "vehicle",
            "issue_category",
            "possible_fault_area",
            "description",
            "symptoms",
            "troubleshooting_result",
            "recommended_action",
            "safety_warning",
            "severity_level",
            "requires_assistance",
            "assistance_requirements",
            "submission_id",
            "diagnostic_snapshot",
            "troubleshooting_status",
            "is_resolved",
            "assistance_requested",
            "created_at",
            "updated_at",
        )
        read_only_fields = fields

    def get_requires_assistance(self, obj):
        has_stored_diagnostics = (
            obj.submission_id is not None or obj.diagnostic_snapshot is not None
        )

        if has_stored_diagnostics:
            snapshot = obj.diagnostic_snapshot
            value = (
                snapshot.get("requires_assistance")
                if isinstance(snapshot, dict)
                else None
            )

            # Malformed stored metadata must not imply assistance is
            # unnecessary or fall back to a mutable live rule.
            return value if type(value) is bool else True

        # Preserve existing legacy behavior.
        if obj.matched_rule is None:
            return True

        return obj.matched_rule.requires_assistance

    def get_assistance_requirements(self, obj):
        snapshot = obj.diagnostic_snapshot

        if not isinstance(snapshot, dict):
            return None

        requirements = snapshot.get("assistance_requirements")

        return deepcopy(requirements) if isinstance(requirements, dict) else None


class IssueReportOutcomeSerializer(serializers.Serializer):
    class Outcome:
        RESOLVED = "resolved"
        UNRESOLVED = "unresolved"
        SKIPPED = "skipped"

    outcome = serializers.ChoiceField(
        choices=(
            (Outcome.RESOLVED, "Resolved"),
            (Outcome.UNRESOLVED, "Unresolved"),
            (Outcome.SKIPPED, "Skipped"),
        )
    )

    def update(self, instance, validated_data):
        outcome = validated_data["outcome"]

        has_stored_diagnostics = (
            instance.submission_id is not None
            or instance.diagnostic_snapshot is not None
        )

        if has_stored_diagnostics:
            request = self.context.get("request")

            if request is None:
                raise serializers.ValidationError({
                    "detail": "Authenticated request context is required.",
                })

            try:
                return update_structured_report_outcome(
                    report_id=instance.pk,
                    driver=request.user,
                    outcome=outcome,
                )
            except DiagnosticServiceError as error:
                # The existing outcome view already handles DRF exceptions.
                api_error = APIException(
                    detail=error.detail,
                    code=error.code,
                )
                api_error.status_code = error.status_code
                raise api_error from None

        # Keep the existing legacy update behavior unchanged.
        instance.troubleshooting_status = outcome
        instance.is_resolved = (
            outcome == self.Outcome.RESOLVED
        )

        instance.save(
            update_fields=[
                "troubleshooting_status",
                "is_resolved",
                "updated_at",
            ]
        )

        return instance
