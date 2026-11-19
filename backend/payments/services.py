"""Server-authoritative Stripe test checkout and verified settlement."""
from datetime import datetime, timedelta, timezone as utc_timezone
from decimal import Decimal
from urllib.parse import urlparse, parse_qsl, urlencode, urlunparse

import stripe
from django.conf import settings
from django.db import transaction
from django.utils import timezone

from service_requests.models import ServiceRequest
from .models import PaymentAttempt, PaymentRecord, StripeWebhookEvent


class PaymentError(Exception):
    def __init__(self, message, code="payment_unavailable", status_code=409):
        self.message = message
        self.code = code
        self.status_code = status_code
        super().__init__(message)


def charge_to_minor(amount):
    """Exact two-decimal LKR to integer cents, never via binary float."""
    if not isinstance(amount, Decimal) or not amount.is_finite():
        raise PaymentError("The recorded charge is unavailable.")
    cents = amount * 100
    if cents != cents.to_integral_value() or cents < 0 or cents > 99999999:
        raise PaymentError("The recorded charge is invalid or exceeds Stripe's test amount limit.")
    return int(cents)


def payment_status_for_request(service_request):
    if service_request.status != ServiceRequest.Status.COMPLETED:
        return "unavailable"
    try:
        record = service_request.payment_record
    except PaymentRecord.DoesNotExist:
        # A historical zero/null charge without an explicit settlement record
        # is not automatically free, paid or payable via Stripe.
        charge = service_request.final_service_charge
        return "pending" if charge is not None and charge > 0 else "unavailable"
    return record.status


def _check_configuration():
    key = getattr(settings, "STRIPE_SECRET_KEY", "")
    success = getattr(settings, "STRIPE_CHECKOUT_SUCCESS_URL", "")
    cancel = getattr(settings, "STRIPE_CHECKOUT_CANCEL_URL", "")
    if not key.startswith(("sk_test_", "rkcs_test_")) or not success or not cancel:
        raise PaymentError(
            "Stripe test checkout is not configured.",
            code="stripe_not_configured",
            status_code=503,
        )
    for url in (success, cancel):
        parsed = urlparse(url)
        if parsed.scheme != "https" or not parsed.netloc or parsed.username:
            raise PaymentError("Configure HTTPS Stripe return URLs.", status_code=503)
    return key, success, cancel


def _eligible_completed_request(driver, request_id):
    try:
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=request_id, driver=driver
        )
    except ServiceRequest.DoesNotExist:
        raise PaymentError("Request not found.", "not_found", 404) from None
    if (service_request.status != ServiceRequest.Status.COMPLETED
            or service_request.accepted_provider_id is None
            or service_request.final_service_charge is None
            or service_request.service_charge_revision < 1):
        raise PaymentError("Complete and confirm the service before paying.")
    return service_request


def _snapshot_matches(payment, request):
    return (
        payment.amount_minor == charge_to_minor(request.final_service_charge)
        and payment.service_charge_revision == request.service_charge_revision
        and payment.currency == "LKR"
    )


def _roadassist_return_url(base_url, request_id):
    """Append only a navigation hint; signed webhook still confirms payment."""
    parsed = urlparse(base_url)
    query = [
        (key, value)
        for key, value in parse_qsl(parsed.query, keep_blank_values=True)
        if key != "request_id"
    ]
    query.append(("request_id", str(request_id)))
    return urlunparse(parsed._replace(query=urlencode(query)))


def _checkout_for_attempt(attempt, payment):
    """Stripe's idempotency key is reused for any uncertain network outcome."""
    key, success, cancel = _check_configuration()
    if timezone.now() - attempt.created_at > timedelta(hours=20):
        raise PaymentError(
            "This checkout could not be confirmed. Contact the administrator to reconcile it; do not pay twice."
        )
    try:
        session = stripe.checkout.Session.create(
            api_key=key,
            idempotency_key=f"roadassist-test-checkout-{attempt.attempt_key}",
            mode="payment",
            allowed_payment_method_types=["card"],
            line_items=[{
                "price_data": {
                    "currency": "lkr",
                    "unit_amount": payment.amount_minor,
                    "product_data": {"name": "RoadAssist completed roadside service"},
                },
                "quantity": 1,
            }],
            client_reference_id=str(payment.service_request_id),
            metadata={
                "attempt_key": str(attempt.attempt_key),
                "service_request_id": str(payment.service_request_id),
                "charge_revision": str(payment.service_charge_revision),
            },
            success_url=_roadassist_return_url(success, payment.service_request_id),
            cancel_url=_roadassist_return_url(cancel, payment.service_request_id),
        )
    except Exception:
        # Unknown result: do not replace the attempt. A later explicit POST
        # reuses the same idempotency key; operators can reconcile after 20h.
        raise PaymentError(
            "Checkout could not be confirmed. Check your connection and try again.",
            code="checkout_uncertain",
            status_code=503,
        ) from None
    # Stripe SDK 17 returns a Session object, not a dictionary.
    # Existing test mocks may already return dictionaries.
    if not isinstance(session, dict):
        session = session.to_dict()

    session_id = session.get("id")
    checkout_url = session.get("url")
    expires = session.get("expires_at")
    parsed = urlparse(checkout_url or "")
    if (not isinstance(session_id, str) or not session_id.startswith("cs_test_")
            or parsed.scheme != "https"
            or parsed.hostname != "checkout.stripe.com"
            or not isinstance(expires, int)):
        raise PaymentError("Stripe returned an unverifiable Checkout session.", status_code=503)
    return session_id, checkout_url, datetime.fromtimestamp(expires, tz=utc_timezone.utc)


def start_checkout(driver, request_id):
    """Reserve in DB, leave transaction, then call Stripe; never charge from UI data."""
    _check_configuration()
    with transaction.atomic():
        request = _eligible_completed_request(driver, request_id)
        amount_minor = charge_to_minor(request.final_service_charge)
        if amount_minor == 0:
            raise PaymentError("No payment is required for this service.")
        # Same driver lock ordering as request creation; a single request has
        # one authoritative PaymentRecord even across concurrent API calls.
        payment, _ = PaymentRecord.objects.get_or_create(
            service_request=request,
            defaults={
                "amount_minor": amount_minor,
                "currency": "LKR",
                "service_charge_revision": request.service_charge_revision,
            },
        )
        if not _snapshot_matches(payment, request):
            raise PaymentError("The recorded payment amount is inconsistent.")
        if payment.status != PaymentRecord.Status.PENDING:
            raise PaymentError("This request has already been settled.", "already_settled")
        attempt = payment.attempts.order_by("-created_at", "-pk").first()
        if attempt is None or attempt.status in (
            PaymentAttempt.Status.EXPIRED, PaymentAttempt.Status.FAILED
        ):
            attempt = PaymentAttempt.objects.create(payment=payment)
        elif attempt.status == PaymentAttempt.Status.OPEN:
            if attempt.expires_at and attempt.expires_at > timezone.now():
                return {"checkout_url": attempt.checkout_url, "payment_status": "pending"}
            # No new session until Stripe confirms expiry; a payment might
            # have succeeded while our webhook was delayed.
            raise PaymentError(
                "Checkout may have expired. Refresh after payment status is confirmed."
            )
        # PREPARING is recoverable with the *same* idempotency key.
        attempt_pk = attempt.pk
        payment_pk = payment.pk

    # No database transaction spans the Stripe network request.
    session_id, url, expires_at = _checkout_for_attempt(attempt, payment)

    with transaction.atomic():
        payment = PaymentRecord.objects.select_for_update().get(pk=payment_pk)
        attempt = PaymentAttempt.objects.select_for_update().get(pk=attempt_pk, payment=payment)
        if payment.status != PaymentRecord.Status.PENDING:
            raise PaymentError("Payment was already confirmed. Refresh the request.", "already_settled")
        if attempt.stripe_session_id not in (None, session_id):
            raise PaymentError("Checkout references do not match.")
        if attempt.status not in (PaymentAttempt.Status.PREPARING, PaymentAttempt.Status.OPEN):
            raise PaymentError("The checkout is no longer available. Refresh the request.")
        attempt.stripe_session_id = session_id
        attempt.checkout_url = url
        attempt.expires_at = expires_at
        attempt.status = PaymentAttempt.Status.OPEN
        attempt.save(update_fields=[
            "stripe_session_id", "checkout_url", "expires_at", "status", "updated_at"
        ])
    return {"checkout_url": url, "payment_status": "pending"}


def handle_verified_stripe_event(event):
    """Only called after Stripe signature verification on the RAW request body."""
    event_type = event.get("type")
    if event_type not in {
        "checkout.session.completed",
        "checkout.session.async_payment_succeeded",
        "checkout.session.async_payment_failed",
        "checkout.session.expired",
    }:
        return
    event_id = event.get("id")
    session = (event.get("data") or {}).get("object") or {}
    session_id = session.get("id")
    metadata = session.get("metadata") or {}
    if (
        not isinstance(event_id, str) or not event_id.startswith("evt_")
        or event.get("livemode") is not False
        or not isinstance(session_id, str) or not session_id.startswith("cs_test_")
        or not isinstance(metadata, dict)
    ):
        raise PaymentError("Invalid Stripe test event.", "invalid_event", 400)
    attempt_key = metadata.get("attempt_key")
    request_id = metadata.get("service_request_id")
    revision = metadata.get("charge_revision")
    with transaction.atomic():
        if StripeWebhookEvent.objects.filter(event_id=event_id).exists():
            return
        try:
            # Lookup only; acquire locks in the same order as Checkout:
            # ServiceRequest -> PaymentRecord -> PaymentAttempt. Avoid
            # joined FOR UPDATE locks and PostgreSQL deadlock inversions.
            known = PaymentAttempt.objects.get(attempt_key=attempt_key)
        except (PaymentAttempt.DoesNotExist, ValueError, TypeError):
            raise PaymentError("Stripe session reference is unknown.", "invalid_event", 400) from None
        payment_id = known.payment_id
        payment_reference = PaymentRecord.objects.only("service_request_id").get(pk=payment_id)
        service_request = ServiceRequest.objects.select_for_update().get(
            pk=payment_reference.service_request_id
        )
        payment = PaymentRecord.objects.select_for_update().get(pk=payment_id)
        attempt = PaymentAttempt.objects.select_for_update().get(pk=known.pk)
        if (attempt.payment_id != payment.pk
                or payment.service_request_id != service_request.pk):
            raise PaymentError("Stripe references were changed.", "invalid_event", 400)
        if (
            request_id != str(service_request.pk)
            or revision != str(payment.service_charge_revision)
            or service_request.status != ServiceRequest.Status.COMPLETED
            or service_request.service_charge_revision != payment.service_charge_revision
            or not _snapshot_matches(payment, service_request)
            or session.get("currency") != "lkr"
            or session.get("amount_total") != payment.amount_minor
            or session.get("mode") != "payment"
            or session.get("client_reference_id") != str(service_request.pk)
            or attempt.stripe_session_id not in (None, session_id)
        ):
            raise PaymentError("Stripe session does not match the completed service.", "invalid_event", 400)
        if attempt.stripe_session_id is None:
            attempt.stripe_session_id = session_id
        if (event_type in ("checkout.session.completed", "checkout.session.async_payment_succeeded")
                and session.get("payment_status") == "paid"):
            intent = session.get("payment_intent")
            if not isinstance(intent, str) or not intent.startswith("pi_"):
                raise PaymentError("Stripe payment is not verified.", "invalid_event", 400)
            if payment.status != PaymentRecord.Status.PAID:
                payment.status = PaymentRecord.Status.PAID
                payment.paid_at = timezone.now()
                payment.stripe_payment_intent_id = intent
                payment.save(update_fields=["status", "paid_at", "stripe_payment_intent_id", "updated_at"])
            elif payment.stripe_payment_intent_id != intent:
                raise PaymentError("Conflicting settlement reference.", "invalid_event", 400)
            attempt.status = PaymentAttempt.Status.PAID
        elif event_type == "checkout.session.expired":
            if payment.status != PaymentRecord.Status.PAID and attempt.status != PaymentAttempt.Status.PAID:
                attempt.status = PaymentAttempt.Status.EXPIRED
        elif event_type == "checkout.session.async_payment_failed":
            if payment.status != PaymentRecord.Status.PAID and attempt.status != PaymentAttempt.Status.PAID:
                attempt.status = PaymentAttempt.Status.FAILED
        # A completed session with unpaid/processing status does not settle.
        attempt.save(update_fields=["stripe_session_id", "status", "updated_at"])
        StripeWebhookEvent.objects.create(event_id=event_id, event_type=event_type)
