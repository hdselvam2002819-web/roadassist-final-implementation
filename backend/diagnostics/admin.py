from django.contrib import admin

from .models import (
    FaultArea,
    IssueCategory,
    IssueReport,
    TroubleshootingRule,
)


@admin.register(IssueCategory)
class IssueCategoryAdmin(admin.ModelAdmin):
    list_display = ('name', 'is_active', 'created_at')
    list_filter = ('is_active',)
    search_fields = ('name',)
    ordering = ('name',)


@admin.register(FaultArea)
class FaultAreaAdmin(admin.ModelAdmin):
    list_display = ('name', 'issue_category', 'is_active')
    list_filter = ('issue_category', 'is_active')
    search_fields = ('name', 'description')
    ordering = ('issue_category__name', 'name')


@admin.register(TroubleshootingRule)
class TroubleshootingRuleAdmin(admin.ModelAdmin):
    list_display = (
        'id',
        'issue_category',
        'fault_area',
        'severity_level',
        'requires_assistance',
        'priority',
        'is_active',
    )
    list_filter = (
        'issue_category',
        'fault_area',
        'severity_level',
        'requires_assistance',
        'is_active',
    )
    search_fields = (
        'symptom_keywords',
        'condition_text',
        'guidance',
    )
    ordering = ('priority', 'id')


@admin.register(IssueReport)
class IssueReportAdmin(admin.ModelAdmin):
    list_display = (
        'id',
        'driver',
        'vehicle',
        'issue_category',
        'possible_fault_area',
        'troubleshooting_status',
        'severity_level',
        'is_resolved',
        'assistance_requested',
        'created_at',
    )
    list_filter = (
        'issue_category',
        'possible_fault_area',
        'troubleshooting_status',
        'severity_level',
        'is_resolved',
        'assistance_requested',
    )
    search_fields = (
        'driver__username',
        'driver__email',
        'vehicle__registration_number',
        'description',
        'symptoms',
    )
    list_select_related = (
        'driver',
        'vehicle',
        'issue_category',
        'possible_fault_area',
        'matched_rule',
    )
    readonly_fields = ('created_at', 'updated_at')