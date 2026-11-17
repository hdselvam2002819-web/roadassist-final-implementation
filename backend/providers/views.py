from django.db import IntegrityError, OperationalError
from rest_framework import generics, serializers, status
from rest_framework.exceptions import NotFound
from rest_framework.permissions import IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView

from accounts.permissions import IsProvider
from vehicles.models import Vehicle
from vehicles.makes import MAKE_CHOICES
from .services import save_capability_batch

from .models import ProviderCapability, ProviderProfile
from .serializers import (
    ProviderAvailabilitySerializer,
    ProviderCapabilitySerializer,
    ProviderCapabilityBatchSerializer,
    ProviderLocationSerializer,
    ProviderProfileSerializer,
)


class ProviderDatabaseErrorMixin:
    """Return safe, non-retry instructions for conflicting/uncertain DB writes."""

    def handle_exception(self, exc):
        if isinstance(exc, IntegrityError):
            return Response(
                {
                    "code": "garage_conflict",
                    "detail": (
                        "The garage data conflicts with an existing record. "
                        "Refresh before another action."
                    ),
                },
                status=status.HTTP_409_CONFLICT,
            )
        if isinstance(exc, OperationalError):
            return Response(
                {
                    "code": "garage_result_unconfirmed",
                    "detail": (
                        "The result could not be confirmed. Refresh the garage "
                        "data; do not automatically repeat the action."
                    ),
                },
                status=status.HTTP_503_SERVICE_UNAVAILABLE,
                headers={
                    "Cache-Control": "no-store",
                },
            )
        return super().handle_exception(exc)


class OwnProviderProfileMixin:
    def get_provider_profile(self):
        try:
            return ProviderProfile.objects.select_related("user").get(
                user=self.request.user
            )
        except ProviderProfile.DoesNotExist:
            raise NotFound("Provider profile not found. Create a profile first.")


class ProviderProfileView(ProviderDatabaseErrorMixin, APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def get(self, request):
        try:
            provider_profile = ProviderProfile.objects.select_related("user").get(
                user=request.user
            )
        except ProviderProfile.DoesNotExist:
            raise NotFound("Provider profile not found. Create a profile first.")

        return Response(
            ProviderProfileSerializer(provider_profile).data,
            status=status.HTTP_200_OK,
        )

    def post(self, request):
        if ProviderProfile.objects.filter(user=request.user).exists():
            raise serializers.ValidationError(
                {
                    "detail": ("This Provider already has a ProviderProfile."),
                }
            )

        serializer = ProviderProfileSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        provider_profile = serializer.save(user=request.user)

        return Response(
            ProviderProfileSerializer(provider_profile).data,
            status=status.HTTP_201_CREATED,
        )

    def patch(self, request):
        try:
            provider_profile = ProviderProfile.objects.get(user=request.user)
        except ProviderProfile.DoesNotExist:
            raise NotFound("Provider profile not found. Create a profile first.")

        serializer = ProviderProfileSerializer(
            provider_profile,
            data=request.data,
            partial=True,
        )
        serializer.is_valid(raise_exception=True)
        updated_profile = serializer.save()

        return Response(
            ProviderProfileSerializer(updated_profile).data,
            status=status.HTTP_200_OK,
        )


class ProviderAvailabilityView(
    ProviderDatabaseErrorMixin,
    OwnProviderProfileMixin,
    generics.GenericAPIView,
):
    serializer_class = ProviderAvailabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ["patch", "options"]

    def patch(self, request):
        provider_profile = self.get_provider_profile()

        serializer = self.get_serializer(
            provider_profile,
            data=request.data,
        )
        serializer.is_valid(raise_exception=True)
        updated_profile = serializer.save()

        return Response(
            {
                "message": "Provider availability updated.",
                "is_available": updated_profile.is_available,
            },
            status=status.HTTP_200_OK,
        )


class ProviderLocationView(
    ProviderDatabaseErrorMixin,
    OwnProviderProfileMixin,
    generics.GenericAPIView,
):
    serializer_class = ProviderLocationSerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ["patch", "options"]

    def patch(self, request):
        provider_profile = self.get_provider_profile()

        serializer = self.get_serializer(
            provider_profile,
            data=request.data,
        )
        serializer.is_valid(raise_exception=True)
        updated_profile = serializer.save()

        return Response(
            {
                "message": "Provider location updated.",
                "latitude": updated_profile.latitude,
                "longitude": updated_profile.longitude,
                "location_label": updated_profile.location_label,
            },
            status=status.HTTP_200_OK,
        )


class ProviderCapabilityListCreateView(
    ProviderDatabaseErrorMixin, generics.ListCreateAPIView
):
    serializer_class = ProviderCapabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]

    def get_queryset(self):
        return (
            ProviderCapability.objects.filter(provider_profile__user=self.request.user)
            .select_related(
                "provider_profile",
                "issue_category",
                "fault_area",
            )
            .order_by(
                "issue_category__name",
                "vehicle_type",
            )
        )

    def perform_create(self, serializer):
        try:
            provider_profile = self.request.user.provider_profile
        except ProviderProfile.DoesNotExist:
            raise serializers.ValidationError(
                {
                    "detail": (
                        "Create a ProviderProfile before adding "
                        "provider capabilities."
                    ),
                }
            )

        serializer.save(provider_profile=provider_profile)


class ProviderCapabilityDetailView(
    ProviderDatabaseErrorMixin, generics.RetrieveUpdateAPIView
):
    serializer_class = ProviderCapabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ["get", "patch", "head", "options"]

    def get_queryset(self):
        return ProviderCapability.objects.filter(
            provider_profile__user=self.request.user
        ).select_related(
            "provider_profile",
            "issue_category",
            "fault_area",
        )


class ProviderCapabilityOptionsView(APIView):
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ["get", "head", "options"]

    def get(self, request):
        return Response(
            {
                "vehicle_types": [
                    {"value": value, "label": label}
                    for value, label in Vehicle.VehicleType.choices
                ],
                "fuel_types": [
                    {"value": value, "label": label}
                    for value, label in Vehicle.FuelType.choices
                    if value != Vehicle.FuelType.OTHER
                ],
                "makes": [
                    {"value": value, "label": label} for value, label in MAKE_CHOICES
                ],
            }
        )


class ProviderCapabilityBatchView(
    ProviderDatabaseErrorMixin,
    OwnProviderProfileMixin,
    APIView,
):
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ["post", "options"]

    def post(self, request):
        profile = self.get_provider_profile()
        serializer = ProviderCapabilityBatchSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        capabilities = save_capability_batch(profile.pk, serializer.validated_data)
        return Response(
            {
                "capabilities": ProviderCapabilitySerializer(
                    capabilities,
                    many=True,
                    context={"request": request},
                ).data,
            },
            status=status.HTTP_201_CREATED,
        )
