"""Authenticated Driver Checkout endpoints and a signature-verified webhook."""
import stripe
from django.conf import settings
from django.db import DatabaseError, IntegrityError
from django.http import HttpResponse
from rest_framework import status
from rest_framework.permissions import AllowAny, IsAuthenticated
from rest_framework.response import Response
from rest_framework.views import APIView

from accounts.permissions import IsDriver
from service_requests.models import ServiceRequest
from .services import (
    PaymentError,
    handle_verified_stripe_event,
    payment_status_for_request,
    start_checkout,
)


def _payment_failure(error):
    return Response(
        {"code": error.code, "detail": error.message},
        status=error.status_code,
        headers={"Cache-Control": "no-store"},
    )


class DriverPaymentStatusView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def get(self, request, pk):
        try:
            service_request = ServiceRequest.objects.get(pk=pk, driver=request.user)
        except ServiceRequest.DoesNotExist:
            return _payment_failure(PaymentError("Request not found.", "not_found", 404))
        return Response(
            {"service_request_id": service_request.pk,
             "payment_status": payment_status_for_request(service_request)},
            headers={"Cache-Control": "no-store"},
        )


class DriverCheckoutView(APIView):
    permission_classes = [IsAuthenticated, IsDriver]

    def post(self, request, pk):
        if request.data not in ({}, None):
            return _payment_failure(PaymentError("No amount or other payment fields are accepted."))
        try:
            result = start_checkout(request.user, pk)
        except PaymentError as error:
            return _payment_failure(error)
        except (DatabaseError, IntegrityError):
            return _payment_failure(PaymentError(
                "Checkout could not be confirmed. Refresh before trying again.",
                "checkout_uncertain", 503
            ))
        return Response(result, status=status.HTTP_200_OK, headers={"Cache-Control": "no-store"})


class StripeWebhookView(APIView):
    permission_classes = [AllowAny]
    authentication_classes = []
    http_method_names = ["post", "options"]

    def post(self, request):
        secret = getattr(settings, "STRIPE_WEBHOOK_SECRET", "")
        if not secret.startswith("whsec_"):
            return Response({"detail": "Webhook unavailable."}, status=503)
        signature = request.headers.get("Stripe-Signature", "")
        try:
            # Never parse JSON before signature verification.
            event = stripe.Webhook.construct_event(
                request.body, signature, secret
            )
            if not isinstance(event, dict):
                event = event.to_dict()
        except Exception:
            return Response({"detail": "Invalid webhook signature or payload."}, status=400)
        try:
            handle_verified_stripe_event(event)
        except PaymentError as error:
            return _payment_failure(error)
        except (DatabaseError, IntegrityError):
            # Retryable: do not acknowledge an event whose settlement did not commit.
            return Response({"detail": "Webhook processing unavailable."}, status=503)
        return Response({"received": True}, status=200)


class PaymentReturnView(APIView):
    """Public browser page: never says paid, never updates the database."""
    permission_classes = [AllowAny]
    authentication_classes = []
    http_method_names = ["get", "head", "options"]

    def get(self, request):
        return HttpResponse(
            "<!doctype html><html lang='en'><head><meta charset='utf-8'>"
            "<meta name='viewport' content='width=device-width,initial-scale=1'>"
            "<title>RoadAssist payment</title></head>"
            "<body style='font:18px system-ui,sans-serif;max-width:560px;"
            "margin:12vh auto;padding:24px'>"
            "<h1>Return to RoadAssist</h1>"
            "<p>Your payment result will be verified by RoadAssist. "
            "Return to the app and open <strong>My Requests</strong> to see "
            "the confirmed payment status.</p>"
            "<p>You may close this browser tab.</p></body></html>",
            content_type="text/html; charset=utf-8",
            headers={"Cache-Control": "no-store"},
        )
