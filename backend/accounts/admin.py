from django.contrib import admin
from django.contrib.auth.admin import GroupAdmin, UserAdmin
from django.contrib.auth.models import Group
from django.contrib.auth import get_permission_codename
from rest_framework_simplejwt.token_blacklist.models import (
    BlacklistedToken,
    OutstandingToken,
)

from .models import User


class SuperuserAccountWrites:
    actions = None

    def has_view_permission(self, request, obj=None):
        opts = self.opts
        codename = get_permission_codename("view", opts)
        return request.user.has_perm(f"{opts.app_label}.{codename}")

    def has_add_permission(self, request):
        return request.user.is_superuser and super().has_add_permission(request)

    def has_change_permission(self, request, obj=None):
        return request.user.is_superuser and super().has_change_permission(
            request, obj
        )

    def has_delete_permission(self, request, obj=None):
        return request.user.is_superuser and super().has_delete_permission(
            request, obj
        )


@admin.register(User)
class CustomUserAdmin(SuperuserAccountWrites, UserAdmin):
    fieldsets = UserAdmin.fieldsets + (
        (
            "RoadAssist account details",
            {"fields": ("role", "phone_number", "is_email_verified", "profile_image")},
        ),
    )

    add_fieldsets = UserAdmin.add_fieldsets + (
        (
            "RoadAssist account details",
            {
                "fields": (
                    "email",
                    "role",
                    "phone_number",
                    "is_email_verified",
                    "profile_image",
                )
            },
        ),
    )

    list_display = (
        "username",
        "email",
        "role",
        "phone_number",
        "is_email_verified",
        "is_staff",
    )
    list_filter = ("role", "is_email_verified", "is_staff", "is_active")
    search_fields = ("username", "email", "phone_number")

    def get_fieldsets(self, request, obj=None):
        if obj is not None and not request.user.is_superuser:
            return (
                (
                    "Account",
                    {
                        "fields": (
                            "username",
                            "email",
                            "role",
                            "phone_number",
                            "is_email_verified",
                            "is_active",
                            "is_staff",
                        )
                    },
                ),
            )
        return super().get_fieldsets(request, obj)


# Group permission assignments must not bypass the User Admin restrictions.
if admin.site.is_registered(Group):
    admin.site.unregister(Group)


@admin.register(Group)
class RoadAssistGroupAdmin(SuperuserAccountWrites, GroupAdmin):
    pass


# Remove only the Admin registrations, not JWT storage or revocation.
for token_model in (OutstandingToken, BlacklistedToken):
    if admin.site.is_registered(token_model):
        admin.site.unregister(token_model)
