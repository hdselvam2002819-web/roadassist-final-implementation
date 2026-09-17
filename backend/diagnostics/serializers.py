from rest_framework import serializers

from vehicles.models import Vehicle
from vehicles.serializers import VehicleSerializer

from .models import FaultArea, IssueCategory, IssueReport


class IssueCategorySerializer(serializers.ModelSerializer):
    class Meta:
        model = IssueCategory
        fields = (
            'id',
            'name',
            'description',
        )
        read_only_fields = fields


class FaultAreaSerializer(serializers.ModelSerializer):
    issue_category_name = serializers.CharField(
        source='issue_category.name',
        read_only=True,
    )

    class Meta:
        model = FaultArea
        fields = (
            'id',
            'issue_category',
            'issue_category_name',
            'name',
            'description',
        )
        read_only_fields = fields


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
        default='',
        trim_whitespace=True,
    )

    def validate(self, attrs):
        request = self.context['request']
        errors = {}

        try:
            vehicle = Vehicle.objects.get(
                pk=attrs['vehicle_id'],
                driver=request.user,
            )
        except Vehicle.DoesNotExist:
            vehicle = None
            errors['vehicle_id'] = (
                'The selected vehicle is unavailable or does not '
                'belong to the authenticated driver.'
            )

        if vehicle is not None and not vehicle.is_active:
            errors['vehicle_id'] = (
                'The selected vehicle is inactive.'
            )

        try:
            issue_category = IssueCategory.objects.get(
                pk=attrs['issue_category_id'],
                is_active=True,
            )
        except IssueCategory.DoesNotExist:
            issue_category = None
            errors['issue_category_id'] = (
                'The selected active issue category was not found.'
            )

        possible_fault_area = None
        possible_fault_area_id = attrs.get(
            'possible_fault_area_id'
        )

        if possible_fault_area_id is not None:
            try:
                possible_fault_area = FaultArea.objects.get(
                    pk=possible_fault_area_id,
                    is_active=True,
                )
            except FaultArea.DoesNotExist:
                errors['possible_fault_area_id'] = (
                    'The selected active fault area was not found.'
                )
            else:
                if (
                    issue_category is not None
                    and possible_fault_area.issue_category_id
                    != issue_category.id
                ):
                    errors['possible_fault_area_id'] = (
                        'The selected fault area does not belong to '
                        'the selected issue category.'
                    )

        if errors:
            raise serializers.ValidationError(errors)

        attrs['vehicle'] = vehicle
        attrs['issue_category'] = issue_category
        attrs['possible_fault_area'] = possible_fault_area

        return attrs


class IssueReportSerializer(serializers.ModelSerializer):
    vehicle = VehicleSerializer(read_only=True)
    issue_category = IssueCategorySerializer(read_only=True)
    possible_fault_area = FaultAreaSerializer(read_only=True)
    requires_assistance = serializers.SerializerMethodField()

    class Meta:
        model = IssueReport
        fields = (
            'id',
            'vehicle',
            'issue_category',
            'possible_fault_area',
            'description',
            'symptoms',
            'troubleshooting_result',
            'recommended_action',
            'safety_warning',
            'severity_level',
            'requires_assistance',
            'troubleshooting_status',
            'is_resolved',
            'assistance_requested',
            'created_at',
            'updated_at',
        )
        read_only_fields = fields

    def get_requires_assistance(self, obj):
        if obj.matched_rule is None:
            return True

        return obj.matched_rule.requires_assistance


class IssueReportOutcomeSerializer(serializers.Serializer):
    class Outcome:
        RESOLVED = 'resolved'
        UNRESOLVED = 'unresolved'
        SKIPPED = 'skipped'

    outcome = serializers.ChoiceField(
        choices=(
            (Outcome.RESOLVED, 'Resolved'),
            (Outcome.UNRESOLVED, 'Unresolved'),
            (Outcome.SKIPPED, 'Skipped'),
        )
    )

    def update(self, instance, validated_data):
        outcome = validated_data['outcome']

        instance.troubleshooting_status = outcome
        instance.is_resolved = (
            outcome == self.Outcome.RESOLVED
        )

        instance.save(
            update_fields=[
                'troubleshooting_status',
                'is_resolved',
                'updated_at',
            ]
        )

        return instance