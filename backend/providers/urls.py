from django.urls import path

from .views import (
    ProviderAvailabilityView,
    ProviderCapabilityDetailView,
    ProviderCapabilityListCreateView,
    ProviderCapabilityOptionsView,
    ProviderCapabilityBatchView,
    ProviderLocationView,
    ProviderProfileView,
)

app_name = "providers"


urlpatterns = [
    path(
        "profile/",
        ProviderProfileView.as_view(),
        name="provider-profile",
    ),
    path(
        "availability/",
        ProviderAvailabilityView.as_view(),
        name="provider-availability",
    ),
    path(
        "location/",
        ProviderLocationView.as_view(),
        name="provider-location",
    ),
    path(
        "capabilities/",
        ProviderCapabilityListCreateView.as_view(),
        name="provider-capability-list-create",
    ),
    path(
        "capabilities/options/",
        ProviderCapabilityOptionsView.as_view(),
        name="provider-capability-options",
    ),
    path(
        "capabilities/batch/",
        ProviderCapabilityBatchView.as_view(),
        name="provider-capability-batch",
    ),
    path(
        "capabilities/<int:pk>/",
        ProviderCapabilityDetailView.as_view(),
        name="provider-capability-detail",
    ),
]
