from rest_framework import generics
from rest_framework.permissions import IsAuthenticated

from accounts.permissions import IsDriver

from .models import Vehicle
from .serializers import VehicleSerializer


class VehicleListCreateView(generics.ListCreateAPIView):
    serializer_class = VehicleSerializer
    permission_classes = [IsAuthenticated, IsDriver]

    def get_queryset(self):
        return Vehicle.objects.filter(
            driver=self.request.user
        ).order_by('-created_at')

    def perform_create(self, serializer):
        serializer.save(driver=self.request.user)


class VehicleDetailView(generics.RetrieveUpdateAPIView):
    serializer_class = VehicleSerializer
    permission_classes = [IsAuthenticated, IsDriver]
    http_method_names = ['get', 'patch', 'head', 'options']

    def get_queryset(self):
        return Vehicle.objects.filter(
            driver=self.request.user
        )