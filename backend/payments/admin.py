"""Read-only payment audit in Django Admin (no manual paid overrides)."""

from django.contrib import admin
from django.contrib.auth import get_permission_codename

from .models import PaymentRecord, PaymentAttempt, StripeWebhookEvent


class ReadOnlyPaymentAdmin(admin.ModelAdmin):
    actions = None

    def has_view_permission(self, request, obj=None):
        opts = self.opts
        codename = get_permission_codename("view", opts)
        return request.user.has_perm(f"{opts.app_label}.{codename}")

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    def has_delete_permission(self, request, obj=None):
        return False





@admin.register(PaymentRecord)
class PaymentRecordAdmin(ReadOnlyPaymentAdmin):
    list_display = ("id", "service_request_id", "status", "currency",
                    "amount_minor", "paid_at")
    list_filter = ("status", "currency")
    search_fields = ("service_request__id", "stripe_payment_intent_id")
    readonly_fields = ("service_request", "amount_minor", "currency",
                       "service_charge_revision", "status", "paid_at",
                       "stripe_payment_intent_id", "created_at", "updated_at")


@admin.register(PaymentAttempt)
class PaymentAttemptAdmin(ReadOnlyPaymentAdmin):
    list_display = ("id", "payment_id", "status", "created_at", "expires_at")
    list_filter = ("status",)
    search_fields = ("stripe_session_id", "attempt_key")
    exclude = ("checkout_url",)


@admin.register(StripeWebhookEvent)
class StripeWebhookEventAdmin(ReadOnlyPaymentAdmin):
    list_display = ("event_type", "processed_at")
    list_filter = ("event_type",)
    search_fields = ("event_id",)
