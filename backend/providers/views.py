from rest_framework import generics, serializers, status
from rest_framework.exceptions import NotFound
from rest_framework.permissions import IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView

from accounts.permissions import IsProvider

from .models import ProviderCapability, ProviderProfile
from .serializers import (
    ProviderAvailabilitySerializer,
    ProviderCapabilitySerializer,
    ProviderLocationSerializer,
    ProviderProfileSerializer,
)


class OwnProviderProfileMixin:
    def get_provider_profile(self):
        try:
            return (
                ProviderProfile.objects
                .select_related('user')
                .get(user=self.request.user)
            )
        except ProviderProfile.DoesNotExist:
            raise NotFound(
                'Provider profile not found. Create a profile first.'
            )


class ProviderProfileView(APIView):
    permission_classes = [IsAuthenticated, IsProvider]

    def get(self, request):
        try:
            provider_profile = (
                ProviderProfile.objects
                .select_related('user')
                .get(user=request.user)
            )
        except ProviderProfile.DoesNotExist:
            raise NotFound(
                'Provider profile not found. Create a profile first.'
            )

        return Response(
            ProviderProfileSerializer(provider_profile).data,
            status=status.HTTP_200_OK,
        )

    def post(self, request):
        if ProviderProfile.objects.filter(
            user=request.user
        ).exists():
            raise serializers.ValidationError({
                'detail': (
                    'This Provider already has a ProviderProfile.'
                ),
            })

        serializer = ProviderProfileSerializer(
            data=request.data
        )
        serializer.is_valid(raise_exception=True)
        provider_profile = serializer.save(user=request.user)

        return Response(
            ProviderProfileSerializer(provider_profile).data,
            status=status.HTTP_201_CREATED,
        )

    def patch(self, request):
        try:
            provider_profile = ProviderProfile.objects.get(
                user=request.user
            )
        except ProviderProfile.DoesNotExist:
            raise NotFound(
                'Provider profile not found. Create a profile first.'
            )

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
    OwnProviderProfileMixin,
    generics.GenericAPIView,
):
    serializer_class = ProviderAvailabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ['patch', 'options']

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
                'message': 'Provider availability updated.',
                'is_available': updated_profile.is_available,
            },
            status=status.HTTP_200_OK,
        )


class ProviderLocationView(
    OwnProviderProfileMixin,
    generics.GenericAPIView,
):
    serializer_class = ProviderLocationSerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ['patch', 'options']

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
                'message': 'Provider location updated.',
                'latitude': updated_profile.latitude,
                'longitude': updated_profile.longitude,
            },
            status=status.HTTP_200_OK,
        )


class ProviderCapabilityListCreateView(
    generics.ListCreateAPIView
):
    serializer_class = ProviderCapabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]

    def get_queryset(self):
        return (
            ProviderCapability.objects
            .filter(
                provider_profile__user=self.request.user
            )
            .select_related(
                'provider_profile',
                'issue_category',
                'fault_area',
            )
            .order_by(
                'issue_category__name',
                'vehicle_type',
            )
        )

    def perform_create(self, serializer):
        try:
            provider_profile = self.request.user.provider_profile
        except ProviderProfile.DoesNotExist:
            raise serializers.ValidationError({
                'detail': (
                    'Create a ProviderProfile before adding '
                    'provider capabilities.'
                ),
            })

        serializer.save(
            provider_profile=provider_profile
        )


class ProviderCapabilityDetailView(
    generics.RetrieveUpdateAPIView
):
    serializer_class = ProviderCapabilitySerializer
    permission_classes = [IsAuthenticated, IsProvider]
    http_method_names = ['get', 'patch', 'head', 'options']

    def get_queryset(self):
        return (
            ProviderCapability.objects
            .filter(
                provider_profile__user=self.request.user
            )
            .select_related(
                'provider_profile',
                'issue_category',
                'fault_area',
            )
        )