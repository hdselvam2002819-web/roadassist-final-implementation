from django.contrib import admin

from .models import Vehicle


@admin.register(Vehicle)
class VehicleAdmin(admin.ModelAdmin):
    actions = None

    list_display = (
        'registration_number',
        'make',
        'model',
        'year',
        'vehicle_type',
        'fuel_type',
        'driver',
        'is_active',
    )
    list_filter = ('vehicle_type', 'fuel_type', 'is_active')
    search_fields = (
        'registration_number',
        'make',
        'model',
        'driver__username',
        'driver__email',
    )
    list_select_related = ('driver',)
    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False
