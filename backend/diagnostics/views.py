from django.conf import settings
from django.core.exceptions import ValidationError as DjangoValidationError
from django.db import DatabaseError

from rest_framework import generics, serializers, status
from rest_framework.exceptions import ParseError, UnsupportedMediaType
from rest_framework.parsers import JSONParser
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
    StructuredIssueCategorySerializer,
    StructuredQuestionsRequestSerializer,
    StructuredTroubleshootRequestSerializer,
    TroubleshootRequestSerializer,
)
from .services import (
    DIAGNOSTIC_SAFETY_NOTICE,
    DiagnosticServiceError,
    find_troubleshooting_rule,
    get_structured_categories,
    get_structured_questionnaire,
    submit_structured_diagnostics,
)
from .skip import (
    SkipTroubleshootingRequestSerializer,
    submit_skipped_troubleshooting,
)


class _StructuredDiagnosticsAPIView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def handle_exception(self, exc):
        if isinstance(exc, DiagnosticServiceError):
            error = exc
        elif isinstance(exc, serializers.ValidationError):
            error = DiagnosticServiceError(
                "invalid_request",
                exc.detail,
                status_code=status.HTTP_400_BAD_REQUEST,
            )
        elif isinstance(exc, ParseError):
            # Do not return parser diagnostics that may contain submitted text.
            error = DiagnosticServiceError(
                "invalid_json",
                "Supply a valid JSON request body.",
                status_code=status.HTTP_400_BAD_REQUEST,
            )
        elif isinstance(exc, UnsupportedMediaType):
            error = DiagnosticServiceError(
                "unsupported_media_type",
                "Use Content-Type: application/json.",
                status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            )
        else:
            # Preserve DRF authentication headers, permission handling,
            # method-not-allowed responses and unexpected-error behavior.
            return super().handle_exception(exc)

        response = Response(
            error.as_response_data(),
            status=error.status_code,
        )
        response.exception = True
        return response


class StructuredIssueCategoryListView(_StructuredDiagnosticsAPIView):
    http_method_names = ["get", "head", "options"]

    def get(self, request):
        categories = get_structured_categories(driver=request.user)

        serializer = StructuredIssueCategorySerializer(
            categories,
            many=True,
            context={"request": request, "view": self},
        )

        return Response(
            serializer.data,
            status=status.HTTP_200_OK,
        )


class StructuredQuestionsView(_StructuredDiagnosticsAPIView):
    http_method_names = ["get", "head", "options"]

    def get(self, request):
        serializer = StructuredQuestionsRequestSerializer(
            data=request.query_params,
            context={"request": request, "view": self},
        )
        serializer.is_valid(raise_exception=True)

        questionnaire = get_structured_questionnaire(
            driver=request.user,
            **serializer.validated_data,
        )

        return Response(
            questionnaire,
            status=status.HTTP_200_OK,
        )


class StructuredTroubleshootView(_StructuredDiagnosticsAPIView):
    http_method_names = ["post", "options"]
    parser_classes = [JSONParser]

    def post(self, request):
        serializer = StructuredTroubleshootRequestSerializer(
            data=request.data,
            context={"request": request, "view": self},
        )
        serializer.is_valid(raise_exception=True)

        # Do not wrap this call in another atomic block.
        # The service owns its durable transaction.
        result = submit_structured_diagnostics(
            driver=request.user,
            validated_data=serializer.validated_data,
        )

        try:
            report_data = IssueReportSerializer(
                result.report,
                context={"request": request, "view": self},
            ).data
        except DatabaseError:
            # Related-object serialization can query the database after
            # the service has already confirmed persistence.
            # Do not misreport that as an unsuccessful save.
            snapshot = result.report.diagnostic_snapshot

            preliminary_guidance = (
                {
                    key: snapshot.get(key)
                    for key in (
                        "troubleshooting_result",
                        "recommended_action",
                        "safety_warning",
                        "severity_level",
                        "requires_assistance",
                        "driving_safety_confirmed",
                    )
                }
                if isinstance(snapshot, dict)
                else None
            )

            return Response(
                {
                    "code": "saved_report_response_unavailable",
                    "detail": (
                        "The report is saved, but its full response is "
                        "temporarily unavailable. If you retry, keep the "
                        "same submission ID and unchanged information."
                    ),
                    "persistence_confirmed": True,
                    "issue_report_id": result.report.pk,
                    "replayed": result.replayed,
                    "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
                    "preliminary_guidance": preliminary_guidance,
                },
                status=status.HTTP_503_SERVICE_UNAVAILABLE,
            )

        return Response(
            {
                "message": (
                    "Structured troubleshooting report created."
                    if result.created
                    else "Previously saved troubleshooting report returned."
                ),
                "persistence_confirmed": True,
                "issue_report_id": result.report.pk,
                "replayed": result.replayed,
                "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
                "issue_report": report_data,
            },
            status=(status.HTTP_201_CREATED if result.created else status.HTTP_200_OK),
        )


class StructuredSkipView(_StructuredDiagnosticsAPIView):
    """Save a skipped-troubleshooting report; never request a provider here."""

    http_method_names = ["post", "options"]
    parser_classes = [JSONParser]

    def post(self, request):
        serializer = SkipTroubleshootingRequestSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        result = submit_skipped_troubleshooting(
            driver=request.user,
            validated_data=serializer.validated_data,
        )

        try:
            report_data = IssueReportSerializer(
                result.report,
                context={"request": request, "view": self},
            ).data
        except DatabaseError:
            # Persistence has already been confirmed. The caller must keep
            # its submission UUID and retry unchanged to recover details.
            return Response(
                {
                    "code": "saved_report_response_unavailable",
                    "detail": (
                        "The report was saved but its full response is "
                        "temporarily unavailable. Retry the same "
                        "submission ID with unchanged information."
                    ),
                    "persistence_confirmed": True,
                    "issue_report_id": result.report.pk,
                    "replayed": result.replayed,
                    "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
                },
                status=status.HTTP_503_SERVICE_UNAVAILABLE,
            )

        return Response(
            {
                "message": (
                    "Troubleshooting-skipped report created."
                    if result.created
                    else "Previously saved skipped report returned."
                ),
                "persistence_confirmed": True,
                "issue_report_id": result.report.pk,
                "replayed": result.replayed,
                "safety_notice": DIAGNOSTIC_SAFETY_NOTICE,
                "issue_report": report_data,
            },
            status=(status.HTTP_201_CREATED if result.created else status.HTTP_200_OK),
        )


class IssueCategoryListView(generics.ListAPIView):
    serializer_class = IssueCategorySerializer
    permission_classes = [IsAuthenticated]

    def get_queryset(self):
        return IssueCategory.objects.filter(is_active=True).order_by("name")


class FaultAreaListView(generics.ListAPIView):
    serializer_class = FaultAreaSerializer
    permission_classes = [IsAuthenticated]

    def get_queryset(self):
        queryset = (
            FaultArea.objects.filter(
                is_active=True,
                issue_category__is_active=True,
            )
            .select_related("issue_category")
            .order_by("issue_category__name", "name")
        )

        issue_category = self.request.query_params.get("issue_category")

        if issue_category:
            try:
                issue_category_id = int(issue_category)
            except (TypeError, ValueError):
                raise serializers.ValidationError(
                    {
                        "issue_category": (
                            "Issue category must be a valid integer ID."
                        ),
                    }
                )

            if issue_category_id < 1:
                raise serializers.ValidationError(
                    {
                        "issue_category": (
                            "Issue category must be a positive integer ID."
                        ),
                    }
                )

            queryset = queryset.filter(issue_category_id=issue_category_id)

        return queryset


class TroubleshootView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]
    http_method_names = ["post", "options"]

    def post(self, request):
        if not settings.ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED:
            return Response(
                {
                    "code": "legacy_diagnostics_retired",
                    "detail": (
                        "Keyword troubleshooting has been retired. "
                        "Use /api/diagnostics/v1/troubleshoot/."
                    ),
                },
                status=status.HTTP_410_GONE,
            )
        serializer = TroubleshootRequestSerializer(
            data=request.data,
            context={"request": request},
        )
        serializer.is_valid(raise_exception=True)

        vehicle = serializer.validated_data["vehicle"]
        issue_category = serializer.validated_data["issue_category"]

        if issue_category.code is not None:
            raise serializers.ValidationError(
                {
                    "issue_category_id": (
                        "This category requires structured troubleshooting. "
                        "Use /api/diagnostics/v1/troubleshoot/."
                    ),
                }
            )

        possible_fault_area = serializer.validated_data["possible_fault_area"]
        description = serializer.validated_data["description"]
        symptoms = serializer.validated_data["symptoms"]

        matched_rule = find_troubleshooting_rule(
            issue_category=issue_category,
            possible_fault_area=possible_fault_area,
            description=description,
            symptoms=symptoms,
        )

        if matched_rule is not None:
            troubleshooting_result = (
                "A preliminary rule-based guidance match was found. "
                "This is not a confirmed mechanical diagnosis."
            )
            recommended_action = matched_rule.guidance
            safety_warning = matched_rule.safety_warning
            severity_level = matched_rule.severity_level
            response_message = "Rule-based troubleshooting guidance found."
        else:
            troubleshooting_result = (
                "No specific troubleshooting rule matched the "
                "reported symptoms. No mechanical diagnosis was made."
            )
            recommended_action = (
                "Stop troubleshooting if it may be unsafe and request "
                "assistance from a qualified service provider."
            )
            safety_warning = (
                "If the vehicle may be unsafe to operate, move to a "
                "safe location where possible and do not continue driving."
            )
            severity_level = SeverityLevel.HIGH
            response_message = (
                "No specific rule matched. Professional assistance " "is recommended."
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
            troubleshooting_status=(IssueReport.TroubleshootingStatus.GUIDANCE_SHOWN),
            is_resolved=False,
            assistance_requested=False,
        )

        try:
            issue_report.full_clean()
        except DjangoValidationError as error:
            if hasattr(error, "message_dict"):
                raise serializers.ValidationError(error.message_dict)

            raise serializers.ValidationError(
                {
                    "detail": error.messages,
                }
            )

        issue_report.save()

        return Response(
            {
                "message": response_message,
                "issue_report_id": issue_report.id,
                "issue_report": IssueReportSerializer(issue_report).data,
            },
            status=status.HTTP_201_CREATED,
        )


class IssueReportListView(generics.ListAPIView):
    serializer_class = IssueReportSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return (
            IssueReport.objects.filter(driver=self.request.user)
            .select_related(
                "vehicle",
                "issue_category",
                "possible_fault_area",
                "matched_rule",
            )
            .order_by("-created_at")
        )


class IssueReportDetailView(generics.RetrieveAPIView):
    serializer_class = IssueReportSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return IssueReport.objects.filter(driver=self.request.user).select_related(
            "vehicle",
            "issue_category",
            "possible_fault_area",
            "matched_rule",
        )


class IssueReportOutcomeView(generics.GenericAPIView):
    serializer_class = IssueReportOutcomeSerializer
    permission_classes = [IsAuthenticated, IsDriver]
    http_method_names = ["patch", "options"]

    def get_queryset(self):
        return IssueReport.objects.filter(driver=self.request.user)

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
                "message": "Troubleshooting outcome updated.",
                "issue_report": IssueReportSerializer(updated_report).data,
            },
            status=status.HTTP_200_OK,
        )
