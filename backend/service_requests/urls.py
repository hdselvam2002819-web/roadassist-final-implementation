from django.urls import path

from .views import (
    DriverAssistanceEligibilityView,
    DriverCancelServiceRequestView,
    DriverConfirmCompletionView,
    DriverServiceRequestDetailView,
    DriverServiceRequestListCreateView,
    ProviderAcceptMatchView,
    ProviderAssignedRequestDetailView,
    ProviderAssignedRequestListView,
    ProviderAssignedStatusView,
    ProviderIncomingMatchListView,
    ProviderRejectMatchView,
)

app_name = "service_requests"


urlpatterns = [
    path(
        "eligibility/",
        DriverAssistanceEligibilityView.as_view(),
        name="driver-assistance-eligibility",
    ),
    path(
        "",
        DriverServiceRequestListCreateView.as_view(),
        name="driver-request-list-create",
    ),
    path(
        "provider/incoming/",
        ProviderIncomingMatchListView.as_view(),
        name="provider-incoming",
    ),
    path(
        "provider/matches/<int:match_id>/accept/",
        ProviderAcceptMatchView.as_view(),
        name="provider-match-accept",
    ),
    path(
        "provider/matches/<int:match_id>/reject/",
        ProviderRejectMatchView.as_view(),
        name="provider-match-reject",
    ),
    path(
        "provider/assigned/",
        ProviderAssignedRequestListView.as_view(),
        name="provider-assigned-list",
    ),
    path(
        "provider/assigned/<int:pk>/",
        ProviderAssignedRequestDetailView.as_view(),
        name="provider-assigned-detail",
    ),
    path(
        "provider/assigned/<int:pk>/status/",
        ProviderAssignedStatusView.as_view(),
        name="provider-assigned-status",
    ),
    path(
        "<int:pk>/confirm-completion/",
        DriverConfirmCompletionView.as_view(),
        name="driver-confirm-completion",
    ),
    path(
        "<int:pk>/cancel/",
        DriverCancelServiceRequestView.as_view(),
        name="driver-request-cancel",
    ),
    path(
        "<int:pk>/",
        DriverServiceRequestDetailView.as_view(),
        name="driver-request-detail",
    ),
]
