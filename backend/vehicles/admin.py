from django.contrib import admin

from .models import Vehicle


@admin.register(Vehicle)
class VehicleAdmin(admin.ModelAdmin):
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