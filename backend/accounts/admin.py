from django.contrib import admin
from django.contrib.auth.admin import UserAdmin

from .models import User


@admin.register(User)
class CustomUserAdmin(UserAdmin):
    fieldsets = UserAdmin.fieldsets + (
        ('RoadAssist account details', {
            'fields': ('role', 'phone_number', 'is_email_verified', 'profile_image'),
        }),
    )

    add_fieldsets = UserAdmin.add_fieldsets + (
        ('RoadAssist account details', {
            'fields': ('email', 'role', 'phone_number', 'is_email_verified', 'profile_image'),
        }),
    )

    list_display = (
        'username',
        'email',
        'role',
        'phone_number',
        'is_email_verified',
        'is_staff',
    )
    list_filter = ('role', 'is_email_verified', 'is_staff', 'is_active')
    search_fields = ('username', 'email', 'phone_number')