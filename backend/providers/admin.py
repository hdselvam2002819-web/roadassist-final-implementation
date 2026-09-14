from django.contrib import admin

from .models import ProviderCapability, ProviderProfile


@admin.register(ProviderProfile)
class ProviderProfileAdmin(admin.ModelAdmin):
    list_display = (
        'business_name',
        'user',
        'provider_type',
        'contact_number',
        'city_or_area',
        'service_radius_km',
        'is_available',
        'is_verified',
        'is_active',
    )
    list_filter = (
        'provider_type',
        'is_available',
        'is_verified',
        'is_active',
        'city_or_area',
    )
    search_fields = (
        'business_name',
        'user__username',
        'user__email',
        'contact_number',
        'city_or_area',
    )
    list_select_related = ('user',)

    readonly_fields = ('created_at', 'updated_at')


@admin.register(ProviderCapability)
class ProviderCapabilityAdmin(admin.ModelAdmin):
    list_display = (
        'provider_profile',
        'issue_category',
        'fault_area',
        'vehicle_type',
        'can_handle_emergency',
        'is_active',
    )
    list_filter = (
        'issue_category',
        'fault_area',
        'vehicle_type',
        'can_handle_emergency',
        'is_active',
    )
    search_fields = (
        'provider_profile__business_name',
        'issue_category__name',
        'fault_area__name',
        'notes',
    )
    list_select_related = (
        'provider_profile',
        'issue_category',
        'fault_area',
    )

    readonly_fields = ('created_at', 'updated_at')