from django.core.exceptions import ValidationError as DjangoValidationError
from rest_framework import generics, serializers, status
from rest_framework.permissions import IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView

from accounts.permissions import IsDriver

from .models import (
    FaultArea,
    IssueCategory,
    IssueReport,
    SeverityLevel,
)
from .serializers import (
    FaultAreaSerializer,
    IssueCategorySerializer,
    IssueReportOutcomeSerializer,
    IssueReportSerializer,
    TroubleshootRequestSerializer,
)
from .services import find_troubleshooting_rule


class IssueCategoryListView(generics.ListAPIView):
    serializer_class = IssueCategorySerializer
    permission_classes = [IsAuthenticated]

    def get_queryset(self):
        return IssueCategory.objects.filter(
            is_active=True
        ).order_by('name')


class FaultAreaListView(generics.ListAPIView):
    serializer_class = FaultAreaSerializer
    permission_classes = [IsAuthenticated]

    def get_queryset(self):
        queryset = (
            FaultArea.objects
            .filter(
                is_active=True,
                issue_category__is_active=True,
            )
            .select_related('issue_category')
            .order_by('issue_category__name', 'name')
        )

        issue_category = self.request.query_params.get(
            'issue_category'
        )

        if issue_category:
            try:
                issue_category_id = int(issue_category)
            except (TypeError, ValueError):
                raise serializers.ValidationError({
                    'issue_category': (
                        'Issue category must be a valid integer ID.'
                    ),
                })

            if issue_category_id < 1:
                raise serializers.ValidationError({
                    'issue_category': (
                        'Issue category must be a positive integer ID.'
                    ),
                })

            queryset = queryset.filter(
                issue_category_id=issue_category_id
            )

        return queryset


class TroubleshootView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def post(self, request):
        serializer = TroubleshootRequestSerializer(
            data=request.data,
            context={'request': request},
        )
        serializer.is_valid(raise_exception=True)

        vehicle = serializer.validated_data['vehicle']
        issue_category = serializer.validated_data[
            'issue_category'
        ]
        possible_fault_area = serializer.validated_data[
            'possible_fault_area'
        ]
        description = serializer.validated_data['description']
        symptoms = serializer.validated_data['symptoms']

        matched_rule = find_troubleshooting_rule(
            issue_category=issue_category,
            possible_fault_area=possible_fault_area,
            description=description,
            symptoms=symptoms,
        )

        if matched_rule is not None:
            troubleshooting_result = (
                'A preliminary rule-based guidance match was found. '
                'This is not a confirmed mechanical diagnosis.'
            )
            recommended_action = matched_rule.guidance
            safety_warning = matched_rule.safety_warning
            severity_level = matched_rule.severity_level
            response_message = (
                'Rule-based troubleshooting guidance found.'
            )
        else:
            troubleshooting_result = (
                'No specific troubleshooting rule matched the '
                'reported symptoms. No mechanical diagnosis was made.'
            )
            recommended_action = (
                'Stop troubleshooting if it may be unsafe and request '
                'assistance from a qualified service provider.'
            )
            safety_warning = (
                'If the vehicle may be unsafe to operate, move to a '
                'safe location where possible and do not continue driving.'
            )
            severity_level = SeverityLevel.HIGH
            response_message = (
                'No specific rule matched. Professional assistance '
                'is recommended.'
            )

        issue_report = IssueReport(
            driver=request.user,
            vehicle=vehicle,
            issue_category=issue_category,
            possible_fault_area=possible_fault_area,
            matched_rule=matched_rule,
            description=description,
            symptoms=symptoms,
            troubleshooting_result=troubleshooting_result,
            recommended_action=recommended_action,
            safety_warning=safety_warning,
            severity_level=severity_level,
            troubleshooting_status=(
                IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN
            ),
            is_resolved=False,
            assistance_requested=False,
        )

        try:
            issue_report.full_clean()
        except DjangoValidationError as error:
            if hasattr(error, 'message_dict'):
                raise serializers.ValidationError(
                    error.message_dict
                )

            raise serializers.ValidationError({
                'detail': error.messages,
            })

        issue_report.save()

        return Response(
            {
                'message': response_message,
                'issue_report_id': issue_report.id,
                'issue_report': IssueReportSerializer(
                    issue_report
                ).data,
            },
            status=status.HTTP_201_CREATED,
        )


class IssueReportListView(generics.ListAPIView):
    serializer_class = IssueReportSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return (
            IssueReport.objects
            .filter(driver=self.request.user)
            .select_related(
                'vehicle',
                'issue_category',
                'possible_fault_area',
                'matched_rule',
            )
            .order_by('-created_at')
        )


class IssueReportDetailView(generics.RetrieveAPIView):
    serializer_class = IssueReportSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return (
            IssueReport.objects
            .filter(driver=self.request.user)
            .select_related(
                'vehicle',
                'issue_category',
                'possible_fault_area',
                'matched_rule',
            )
        )


class IssueReportOutcomeView(generics.GenericAPIView):
    serializer_class = IssueReportOutcomeSerializer
    permission_classes = [IsAuthenticated, IsDriver]
    http_method_names = ['patch', 'options']

    def get_queryset(self):
        return IssueReport.objects.filter(
            driver=self.request.user
        )

    def patch(self, request, *args, **kwargs):
        issue_report = self.get_object()

        serializer = self.get_serializer(
            issue_report,
            data=request.data,
        )
        serializer.is_valid(raise_exception=True)
        updated_report = serializer.save()

        return Response(
            {
                'message': 'Troubleshooting outcome updated.',
                'issue_report': IssueReportSerializer(
                    updated_report
                ).data,
            },
            status=status.HTTP_200_OK,
        )