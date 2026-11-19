from django.urls import path
from .views import (
    DriverCheckoutView,
    DriverPaymentStatusView,
    PaymentReturnView,
    StripeWebhookView,
)

app_name = "payments"

urlpatterns = [
    path("requests/<int:pk>/checkout/", DriverCheckoutView.as_view(), name="checkout"),
    path("requests/<int:pk>/status/", DriverPaymentStatusView.as_view(), name="status"),
    path("webhook/", StripeWebhookView.as_view(), name="webhook"),
    path("return/", PaymentReturnView.as_view(), name="return"),
]
