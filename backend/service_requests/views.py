from django.db import OperationalError
from rest_framework import generics, serializers, status
from rest_framework.parsers import JSONParser
from rest_framework.permissions import IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView

from accounts.permissions import IsDriver, IsProvider
from matching.models import ProviderMatch
from matching.offer_policy import offer_is_actionable

from .models import ServiceRequest
from .serializers import (
    DriverCompletionConfirmationSerializer,
    ProviderAssignedServiceRequestSerializer,
    AssignedMechanicWriteSerializer,
    ProviderChargeCorrectionSerializer,
    ProviderIncomingMatchSerializer,
    ProviderStatusUpdateSerializer,
    ServiceRequestCreateSerializer,
    ServiceRequestSerializer,
    MatchingRetrySerializer,
)
from .services import (
    ServiceWorkflowConflict,
    ServiceWorkflowError,
    ServiceWorkflowNotFound,
    accept_provider_match,
    cancel_driver_request,
    confirm_driver_completion,
    correct_service_charge,
    create_service_request_and_match,
    get_blocking_request,
    reject_provider_match,
    transition_provider_status,
    save_assigned_mechanic,
    retry_provider_matching,
)


def workflow_error_response(error):
    if isinstance(error.detail, dict):
        response_data = error.detail
    else:
        response_data = {"detail": error.detail}

    if isinstance(error, ServiceWorkflowNotFound):
        response_status = status.HTTP_404_NOT_FOUND
    elif isinstance(error, ServiceWorkflowConflict):
        response_status = status.HTTP_409_CONFLICT
    else:
        response_status = status.HTTP_400_BAD_REQUEST
    return Response(response_data, status=response_status)


class WorkflowDatabaseErrorMixin:
    def handle_exception(self, exc):
        if isinstance(exc, OperationalError):
            return Response(
                {
                    "code": "workflow_confirmation_unavailable",
                    "detail": (
                        "The action could not be confirmed. Refresh the "
                        "request before taking another action. Do not "
                        "automatically repeat the submission."
                    ),
                },
                status=status.HTTP_503_SERVICE_UNAVAILABLE,
                headers={"Cache-Control": "no-store"},
            )
        return super().handle_exception(exc)


def driver_request_queryset(driver):
    return (
        ServiceRequest.objects.filter(driver=driver)
        .select_related(
            "driver",
            "vehicle",
            "issue_report",
            "issue_category",
            "possible_fault_area",
            "accepted_provider",
            "accepted_provider__user",
            "payment_record",
        )
        .prefetch_related("status_history__changed_by")
    )


def provider_assigned_queryset(provider_user):
    return (
        ServiceRequest.objects.filter(accepted_provider__user=provider_user)
        .select_related(
            "driver",
            "vehicle",
            "issue_report",
            "issue_category",
            "possible_fault_area",
            "accepted_provider",
            "accepted_provider__user",
            "payment_record",
        )
        .prefetch_related("status_history__changed_by")
    )


class DriverServiceRequestListCreateView(
    WorkflowDatabaseErrorMixin, generics.GenericAPIView
):
    permission_classes = [IsAuthenticated, IsDriver]

    def get(self, request):
        queryset = driver_request_queryset(request.user)
        requested_status = request.query_params.get("status")
        if requested_status:
            if requested_status not in ServiceRequest.Status.values:
                raise serializers.ValidationError(
                    {"status": "Enter a valid service request status."}
                )
            queryset = queryset.filter(status=requested_status)
        serializer = ServiceRequestSerializer(
            queryset, many=True, context={"request": request}
        )
        return Response(serializer.data, status=status.HTTP_200_OK)

    def post(self, request):
        serializer = ServiceRequestCreateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        try:
            service_request, match_count = create_service_request_and_match(
                driver=request.user, validated_data=serializer.validated_data
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = driver_request_queryset(request.user).get(
            pk=service_request.pk
        )
        if match_count:
            message = f"Roadside assistance requested. {match_count} suitable Provider match(es) found."
        else:
            message = "Roadside assistance requested. No suitable Provider is currently available."
        return Response(
            {
                "message": message,
                "match_count": match_count,
                "service_request": ServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_201_CREATED,
        )


class DriverRetryMatchingView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsDriver]
    parser_classes = [JSONParser]

    def post(self, request, pk):
        serializer = MatchingRetrySerializer(data=request.data)
        serializer.is_valid(raise_exception=True)

        try:
            updated, count = retry_provider_matching(
                service_request_id=pk,
                driver=request.user,
                expected_revision=serializer.validated_data["expected_revision"],
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)

        updated = driver_request_queryset(request.user).get(pk=updated.pk)

        return Response(
            {
                "match_count": count,
                "service_request": ServiceRequestSerializer(
                    updated,
                    context={"request": request},
                ).data,
            },
            status=status.HTTP_200_OK,
            headers={"Cache-Control": "no-store"},
        )


class DriverAssistanceEligibilityView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def get(self, request):
        blocking_request = get_blocking_request(request.user)
        if blocking_request is None:
            reason = "eligible"
        elif blocking_request.status == ServiceRequest.Status.COMPLETED:
            reason = "payment_required"
        else:
            reason = "active_request"
        return Response(
            {"eligible": blocking_request is None, "reason": reason},
            status=status.HTTP_200_OK,
            headers={"Cache-Control": "no-store"},
        )


class DriverServiceRequestDetailView(
    WorkflowDatabaseErrorMixin,
    generics.RetrieveAPIView,
):
    serializer_class = ServiceRequestSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return driver_request_queryset(self.request.user)


class DriverConfirmCompletionView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def post(self, request, pk):
        serializer = DriverCompletionConfirmationSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        try:
            service_request = confirm_driver_completion(
                service_request_id=pk,
                driver=request.user,
                reviewed_service_charge=serializer.validated_data.get(
                    "reviewed_service_charge"
                ),
                reviewed_service_charge_revision=serializer.validated_data.get(
                    "reviewed_service_charge_revision"
                ),
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = driver_request_queryset(request.user).get(
            pk=service_request.pk
        )
        return Response(
            {
                "message": "Service completion confirmed. Check My Requests for payment status.",
                "service_request": ServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )


class DriverCancelServiceRequestView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def post(self, request, pk):
        try:
            service_request = cancel_driver_request(
                service_request_id=pk, driver=request.user
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = driver_request_queryset(request.user).get(
            pk=service_request.pk
        )
        return Response(
            {
                "message": "Service request cancelled.",
                "service_request": ServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )


class ProviderIncomingMatchListView(
    WorkflowDatabaseErrorMixin,
    generics.ListAPIView,
):
    serializer_class = ProviderIncomingMatchSerializer
    permission_classes = [IsAuthenticated, IsProvider]

    def get_queryset(self):
        queryset = (
            ProviderMatch.objects.filter(
                provider_profile__user=self.request.user,
                response_status=ProviderMatch.ResponseStatus.PENDING,
                service_request__status=ServiceRequest.Status.MATCHED,
                service_request__accepted_provider__isnull=True,
            )
            .select_related(
                "provider_profile",
                "matched_capability__provider_profile__user",
                "matched_capability__issue_category",
                "matched_capability__fault_area",
                "service_request__vehicle",
                "service_request__issue_report__vehicle",
                "service_request__issue_report__issue_category",
                "service_request__issue_report__possible_fault_area",
                "service_request__issue_category",
                "service_request__possible_fault_area",
            )
            .order_by("service_request__requested_at", "rank")
        )

        visible_ids = [offer.pk for offer in queryset if offer_is_actionable(offer)]

        return queryset.filter(pk__in=visible_ids)


class ProviderAcceptMatchView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def post(self, request, match_id):
        try:
            service_request, provider_match = accept_provider_match(
                match_id=match_id, provider_user=request.user
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = provider_assigned_queryset(request.user).get(
            pk=service_request.pk
        )
        return Response(
            {
                "message": "Service request accepted.",
                "match_id": provider_match.id,
                "response_status": provider_match.response_status,
                "service_request": ProviderAssignedServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )


class ProviderRejectMatchView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def post(self, request, match_id):
        try:
            service_request, provider_match = reject_provider_match(
                match_id=match_id, provider_user=request.user
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        return Response(
            {
                "message": "Provider match rejected.",
                "match_id": provider_match.id,
                "response_status": provider_match.response_status,
                "service_request_status": service_request.status,
            },
            status=status.HTTP_200_OK,
        )


class ProviderAssignedRequestListView(generics.ListAPIView):
    serializer_class = ProviderAssignedServiceRequestSerializer
    permission_classes = [IsAuthenticated, IsProvider]

    def get_queryset(self):
        return provider_assigned_queryset(self.request.user)


class ProviderAssignedRequestDetailView(generics.RetrieveAPIView):
    serializer_class = ProviderAssignedServiceRequestSerializer
    permission_classes = [IsAuthenticated, IsProvider]

    def get_queryset(self):
        return provider_assigned_queryset(self.request.user)


class ProviderChargeCorrectionView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def patch(self, request, pk):
        serializer = ProviderChargeCorrectionSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        try:
            service_request = correct_service_charge(
                service_request_id=pk,
                provider_user=request.user,
                final_service_charge=serializer.validated_data["final_service_charge"],
                expected_charge_revision=serializer.validated_data[
                    "expected_charge_revision"
                ],
                reason=serializer.validated_data["reason"],
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = provider_assigned_queryset(request.user).get(
            pk=service_request.pk
        )
        return Response(
            {
                "message": (
                    "Service charge corrected. The Driver must review the latest amount."
                ),
                "service_request": ProviderAssignedServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )


class ProviderAssignedMechanicView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]
    parser_classes = [JSONParser]

    # Flutter's authenticated API client supports PATCH for edits. The
    # serializer still requires the complete field set on every save.
    def patch(self, request, pk):
        serializer = AssignedMechanicWriteSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        try:
            saved = save_assigned_mechanic(
                service_request_id=pk,
                provider_user=request.user,
                name=serializer.validated_data["name"],
                phone=serializer.validated_data["phone"],
                live_location_url=serializer.validated_data["live_location_url"],
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        saved = provider_assigned_queryset(request.user).get(pk=saved.pk)
        return Response(
            {
                "message": (
                    "Mechanic details saved. The driver will see the updated "
                    "information in My Requests."
                ),
                "service_request": ProviderAssignedServiceRequestSerializer(
                    saved, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )


class ProviderAssignedStatusView(WorkflowDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def patch(self, request, pk):
        serializer = ProviderStatusUpdateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        try:
            service_request = transition_provider_status(
                service_request_id=pk,
                provider_user=request.user,
                new_status=serializer.validated_data["status"],
                provider_notes=serializer.validated_data.get("provider_notes"),
                final_service_charge=serializer.validated_data.get(
                    "final_service_charge"
                ),
                work_summary=serializer.validated_data.get("work_summary"),
            )
        except ServiceWorkflowError as error:
            return workflow_error_response(error)
        service_request = provider_assigned_queryset(request.user).get(
            pk=service_request.pk
        )
        if service_request.status == ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION:
            message = "Work marked as finished. Waiting for Driver confirmation."
        else:
            message = "Service request status updated."
        return Response(
            {
                "message": message,
                "service_request": ProviderAssignedServiceRequestSerializer(
                    service_request, context={"request": request}
                ).data,
            },
            status=status.HTTP_200_OK,
        )
