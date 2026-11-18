from django.contrib import admin
from django.db.models import Q
from django.core.exceptions import PermissionDenied


from .models import RequestStatusHistory, ServiceRequest


@admin.register(ServiceRequest)
class ServiceRequestAdmin(admin.ModelAdmin):
    list_display = (
        "id",
        "driver",
        "vehicle",
        "issue_category",
        "possible_fault_area",
        "accepted_provider",
        "status",
        "urgency_level",
        "requested_at",
        "accepted_at",
        "completed_at",
        "cancelled_at",
        "created_at",
    )
    list_filter = (
        "status",
        "urgency_level",
        "issue_category",
        "possible_fault_area",
    )
    search_fields = (
        "driver__username",
        "driver__email",
        "vehicle__registration_number",
        "breakdown_address",
        "driver_notes",
    )
    list_select_related = (
        "driver",
        "vehicle",
        "issue_report",
        "issue_category",
        "possible_fault_area",
        "accepted_provider",
    )
    readonly_fields = (
        "status",
        "accepted_provider",
        "accepted_at",
        "completed_at",
        "cancelled_at",
        "final_service_charge",
        "service_charge_currency",
        "service_charge_revision",
        "work_summary",
        "matching_revision",
        "last_matching_attempt_at",
        "created_at",
        "updated_at",
    )

    def has_delete_permission(self, request, obj=None):
        if obj is not None and (
            obj.final_service_charge is not None or obj.provider_matches.exists()
        ):
            return False

        return super().has_delete_permission(request, obj)

    def get_actions(self, request):
        actions = super().get_actions(request)
        actions.pop("delete_selected", None)
        return actions

    def delete_queryset(self, request, queryset):
        if queryset.filter(
            Q(final_service_charge__isnull=False) | Q(provider_matches__isnull=False)
        ).exists():
            raise PermissionDenied(
                "Requests with financial information or offer history "
                "cannot be deleted."
            )

        return super().delete_queryset(request, queryset)


@admin.register(RequestStatusHistory)
class RequestStatusHistoryAdmin(admin.ModelAdmin):
    list_display = (
        "service_request",
        "status",
        "changed_by",
        "note",
        "created_at",
    )
    list_filter = ("status",)
    search_fields = (
        "service_request__vehicle__registration_number",
        "changed_by__username",
        "changed_by__email",
        "note",
    )
    list_select_related = ("service_request", "changed_by")
    readonly_fields = (
        "service_request",
        "status",
        "changed_by",
        "note",
        "created_at",
    )

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False

    def delete_queryset(self, request, queryset):
        raise PermissionDenied("Request history is an append-only workflow audit.")
