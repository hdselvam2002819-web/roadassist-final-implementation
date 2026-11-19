from django.contrib import admin

from .models import ProviderMatch


@admin.register(ProviderMatch)
class ProviderMatchAdmin(admin.ModelAdmin):
    actions = None

    list_display = (
        "service_request",
        "rank",
        "provider_profile",
        "matched_capability",
        "distance_km",
        "match_score",
        "response_status",
        "responded_at",
        "created_at",
    )
    list_filter = (
        "response_status",
        "service_request__issue_category",
        "matched_capability__vehicle_type",
        "created_at",
    )
    search_fields = (
        "provider_profile__business_name",
        "service_request__vehicle__registration_number",
        "match_reason",
    )
    list_select_related = (
        "service_request",
        "provider_profile",
        "matched_capability",
    )
    readonly_fields = (
        "service_request",
        "provider_profile",
        "matched_capability",
        "distance_km",
        "match_score",
        "response_status",
        "responded_at",
        "rank",
        "match_reason",
        "matching_round",
        "offer_number",
        "expires_at",
        "created_at",
    )
    ordering = ("service_request", "rank")

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False
