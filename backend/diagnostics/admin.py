import json

from django.contrib import admin
from django.core.exceptions import PermissionDenied
from django.utils.html import format_html

from .models import (
    FaultArea,
    IssueCategory,
    IssueReport,
    TroubleshootingRule,
)


@admin.register(IssueCategory)
class IssueCategoryAdmin(admin.ModelAdmin):
    list_display = ("name", "code", "is_active", "created_at")
    list_filter = ("is_active",)
    search_fields = ("name", "code")
    ordering = ("name",)
    readonly_fields = ("code",)

    def has_delete_permission(self, request, obj=None):
        if obj is not None and obj.code is not None:
            return False
        return super().has_delete_permission(request, obj)

    def get_actions(self, request):
        actions = super().get_actions(request)
        actions.pop("delete_selected", None)
        return actions


@admin.register(FaultArea)
class FaultAreaAdmin(admin.ModelAdmin):
    list_display = ("name", "code", "issue_category", "is_active")
    list_filter = ("issue_category", "is_active")
    search_fields = ("name", "code", "description")
    ordering = ("issue_category__name", "name")
    readonly_fields = ("code",)

    def get_readonly_fields(self, request, obj=None):
        fields = super().get_readonly_fields(request, obj)
        if obj is not None and obj.code is not None:
            return (*fields, "issue_category")
        return fields

    def has_delete_permission(self, request, obj=None):
        if obj is not None and obj.code is not None:
            return False
        return super().has_delete_permission(request, obj)

    def get_actions(self, request):
        actions = super().get_actions(request)
        actions.pop("delete_selected", None)
        return actions


@admin.register(TroubleshootingRule)
class TroubleshootingRuleAdmin(admin.ModelAdmin):
    list_display = (
        "id",
        "issue_category",
        "fault_area",
        "severity_level",
        "requires_assistance",
        "priority",
        "is_active",
    )
    list_filter = (
        "issue_category",
        "fault_area",
        "severity_level",
        "requires_assistance",
        "is_active",
    )
    search_fields = (
        "symptom_keywords",
        "condition_text",
        "guidance",
    )
    ordering = ("priority", "id")


@admin.register(IssueReport)
class IssueReportAdmin(admin.ModelAdmin):
    list_display = (
        "id",
        "driver",
        "vehicle",
        "issue_category",
        "possible_fault_area",
        "troubleshooting_status",
        "severity_level",
        "is_resolved",
        "assistance_requested",
        "created_at",
    )
    list_filter = (
        "issue_category",
        "possible_fault_area",
        "troubleshooting_status",
        "severity_level",
        "is_resolved",
        "assistance_requested",
    )
    search_fields = (
        "driver__username",
        "driver__email",
        "vehicle__registration_number",
        "description",
        "symptoms",
    )
    list_select_related = (
        "driver",
        "vehicle",
        "issue_category",
        "possible_fault_area",
        "matched_rule",
    )
    readonly_fields = (
        "created_at",
        "updated_at",
        "submission_id",
        "formatted_diagnostic_snapshot",
    )

    @staticmethod
    def _has_structured_metadata(report):
        return (
            report.submission_id is not None
            or report.submission_fingerprint is not None
            or report.diagnostic_snapshot is not None
        )

    def has_change_permission(self, request, obj=None):
        if obj is not None and self._has_structured_metadata(obj):
            return False
        return super().has_change_permission(request, obj)

    def has_delete_permission(self, request, obj=None):
        if obj is not None and self._has_structured_metadata(obj):
            return False
        return super().has_delete_permission(request, obj)

    def get_actions(self, request):
        actions = super().get_actions(request)
        actions.pop("delete_selected", None)
        return actions

    def delete_queryset(self, request, queryset):
        raise PermissionDenied("Bulk deletion of diagnostic reports is disabled.")

    @admin.display(description="Diagnostic snapshot")
    def formatted_diagnostic_snapshot(self, obj):
        if obj is None or obj.diagnostic_snapshot is None:
            return "—"

        snapshot = json.dumps(
            obj.diagnostic_snapshot,
            indent=2,
            ensure_ascii=False,
        )
        return format_html(
            '<pre style="white-space: pre-wrap; overflow-wrap: anywhere;">{}</pre>',
            snapshot,
        )
