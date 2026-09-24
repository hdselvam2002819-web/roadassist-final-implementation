from django.contrib import admin

from .models import RequestStatusHistory, ServiceRequest


@admin.register(ServiceRequest)
class ServiceRequestAdmin(admin.ModelAdmin):
    list_display = (
        'id',
        'driver',
        'vehicle',
        'issue_category',
        'possible_fault_area',
        'accepted_provider',
        'status',
        'urgency_level',
        'requested_at',
        'accepted_at',
        'completed_at',
        'cancelled_at',
        'created_at',
    )
    list_filter = (
        'status',
        'urgency_level',
        'issue_category',
        'possible_fault_area',
    )
    search_fields = (
        'driver__username',
        'driver__email',
        'vehicle__registration_number',
        'breakdown_address',
        'driver_notes',
    )
    list_select_related = (
        'driver',
        'vehicle',
        'issue_report',
        'issue_category',
        'possible_fault_area',
        'accepted_provider',
    )
    readonly_fields = ('created_at', 'updated_at')


@admin.register(RequestStatusHistory)
class RequestStatusHistoryAdmin(admin.ModelAdmin):
    list_display = (
        'service_request',
        'status',
        'changed_by',
        'note',
        'created_at',
    )
    list_filter = ('status',)
    search_fields = (
        'service_request__vehicle__registration_number',
        'changed_by__username',
        'changed_by__email',
        'note',
    )
    list_select_related = ('service_request', 'changed_by')
    readonly_fields = ('created_at',)