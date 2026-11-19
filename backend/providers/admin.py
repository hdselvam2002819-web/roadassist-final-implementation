from django.contrib import admin
from django.core.exceptions import PermissionDenied
from django.db import transaction

from .services import reconcile_availability

from .models import ProviderCapability, ProviderProfile


class PendingGarageApprovalFilter(admin.SimpleListFilter):
    title = "garage approval"
    parameter_name = "garage_approval"

    def lookups(self, request, model_admin):
        return (("pending", "Pending approval"),)

    def queryset(self, request, queryset):
        if self.value() == "pending":
            return queryset.filter(
                provider_type=ProviderProfile.ProviderType.GARAGE,
                is_active=True,
                user__is_active=True,
                user__role="provider",
                is_verified=False,
            )
        return queryset


@admin.register(ProviderProfile)
class ProviderProfileAdmin(admin.ModelAdmin):
    material_fields = ('provider_type', 'business_name', 'contact_number', 'address', 'city_or_area', 'service_radius_km', 'latitude', 'longitude')

    actions = None

    list_display = (
        "business_name",
        "user",
        "provider_type",
        "contact_number",
        "city_or_area",
        "service_radius_km",
        "is_available",
        "is_verified",
        "is_active",
    )
    list_filter = (PendingGarageApprovalFilter, 'provider_type', 'is_available', 'is_verified', 'is_active', 'city_or_area',)
    search_fields = (
        "business_name",
        "user__username",
        "user__email",
        "contact_number",
        "city_or_area",
    )
    list_select_related = ("user",)

    readonly_fields = ('created_at', 'updated_at', 'is_available',)

    def has_add_permission(self, request):
        return request.user.is_superuser and super().has_add_permission(request)

    def has_change_permission(self, request, obj=None):
        if not super().has_change_permission(request, obj):
            return False
        return (
            request.user.is_superuser
            or obj is None
            or obj.provider_type == ProviderProfile.ProviderType.GARAGE
        )

    def has_delete_permission(self, request, obj=None):
        # Historical jobs and matching decisions may reference this garage.
        # Deactivate/revoke approval instead of deleting provider profiles.
        return False

    def get_readonly_fields(self, request, obj=None):
        fields = super().get_readonly_fields(request, obj)
        if obj is None:
            return (*fields, "is_verified")
        if request.user.is_superuser:
            return (*fields, "user")
        # Non-superuser staff may edit only the existing approval flag.
        # Read-only fields are excluded from the bound Django ModelForm.
        return (
            *fields,
            *(
                field.name
                for field in self.model._meta.fields
                if field.editable
                and not field.primary_key
                and field.name not in fields
                and field.name != "is_verified"
            ),
        )

    def save_model(self, request, obj, form, change):
        with transaction.atomic():
            if not change:
                obj.is_verified = False
                obj.is_available = False
                super().save_model(request, obj, form, change)
                return

            current = ProviderProfile.objects.select_for_update().get(pk=obj.pk)
            if not self.has_change_permission(request, current):
                raise PermissionDenied

            # Use the current locked row, not a stale form instance, so
            # an approval cannot silently overwrite a newer availability toggle.
            changed = set(form.changed_data)
            if request.user.is_superuser:
                changed.difference_update(self.get_readonly_fields(request, current))
            else:
                changed.intersection_update({"is_verified"})

            material_changed = any(
                name in changed and getattr(current, name) != getattr(obj, name)
                for name in self.material_fields
            )
            for name in changed:
                setattr(current, name, getattr(obj, name))

            if material_changed:
                current.is_verified = False
                current.is_available = False

            reconcile_availability(current)
            super().save_model(request, current, form, change)
            obj.refresh_from_db()




@admin.register(ProviderCapability)
class ProviderCapabilityAdmin(admin.ModelAdmin):
    list_display = (
        "provider_profile",
        "issue_category",
        "fault_area",
        "vehicle_type",
        "supports_all_makes",
        "is_active",
    )
    list_filter = (
        "issue_category",
        "fault_area",
        "vehicle_type",
        "supports_all_makes",
        "is_active",
    )
    search_fields = (
        "provider_profile__business_name",
        "issue_category__name",
        "fault_area__name",
        "notes",
    )
    list_select_related = (
        "provider_profile",
        "issue_category",
        "fault_area",
    )

    readonly_fields = (
        "provider_profile",
        "issue_category",
        "fault_area",
        "vehicle_type",
        "notes",
        "supported_fuel_types",
        "supported_makes",
        "supports_all_makes",
        "assistance_types",
        "can_handle_emergency",
        "is_active",
        "declaration_key",
        "created_at",
        "updated_at",
    )

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False
