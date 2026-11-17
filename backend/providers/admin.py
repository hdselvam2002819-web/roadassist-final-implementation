from django.contrib import admin
from django.db import transaction

from .services import reconcile_availability

from .models import ProviderCapability, ProviderProfile


@admin.register(ProviderProfile)
class ProviderProfileAdmin(admin.ModelAdmin):
    list_display = (
        "business_name",
        "user",
        "provider_type",
        "contact_number",
        "city_or_area",
        "service_radius_km",
        "is_available",
        "is_verified",
        "is_active",
    )
    list_filter = (
        "provider_type",
        "is_available",
        "is_verified",
        "is_active",
        "city_or_area",
    )
    search_fields = (
        "business_name",
        "user__username",
        "user__email",
        "contact_number",
        "city_or_area",
    )
    list_select_related = ("user",)

    readonly_fields = ("created_at", "updated_at")

    def get_readonly_fields(self, request, obj=None):
        fields = super().get_readonly_fields(request, obj)
        return fields + (("user",) if obj is not None else ())

    def save_model(self, request, obj, form, change):
        # Material modifications require a separate, fresh approval action.
        with transaction.atomic():
            if change:
                original = ProviderProfile.objects.select_for_update().get(pk=obj.pk)
                material_fields = (
                    "provider_type",
                    "business_name",
                    "contact_number",
                    "address",
                    "city_or_area",
                    "service_radius_km",
                    "latitude",
                    "longitude",
                )
                if any(
                    getattr(original, field) != getattr(obj, field)
                    for field in material_fields
                ):
                    obj.is_verified = False
                    obj.is_available = False
            reconcile_availability(obj)
            super().save_model(request, obj, form, change)


@admin.register(ProviderCapability)
class ProviderCapabilityAdmin(admin.ModelAdmin):
    list_display = (
        "provider_profile",
        "issue_category",
        "fault_area",
        "vehicle_type",
        "supports_all_makes",
        "is_active",
    )
    list_filter = (
        "issue_category",
        "fault_area",
        "vehicle_type",
        "supports_all_makes",
        "is_active",
    )
    search_fields = (
        "provider_profile__business_name",
        "issue_category__name",
        "fault_area__name",
        "notes",
    )
    list_select_related = (
        "provider_profile",
        "issue_category",
        "fault_area",
    )

    readonly_fields = (
        "provider_profile",
        "issue_category",
        "fault_area",
        "vehicle_type",
        "notes",
        "supported_fuel_types",
        "supported_makes",
        "supports_all_makes",
        "assistance_types",
        "can_handle_emergency",
        "is_active",
        "declaration_key",
        "created_at",
        "updated_at",
    )

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False
