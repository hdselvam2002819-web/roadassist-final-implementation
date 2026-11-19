"""Phase 7 integration regression tests. No live Stripe API calls."""
from decimal import Decimal
from unittest.mock import patch

from django.test import override_settings
from django.urls import reverse
from rest_framework.test import APITestCase

from service_requests.services import confirm_driver_completion, get_blocking_request
from service_requests.models import ServiceRequest
from service_requests.tests import (
    activate_references, make_driver_vehicle, make_legacy_report,
    make_capability, make_user, stored_request,
)
from .models import PaymentAttempt, PaymentRecord, StripeWebhookEvent


@override_settings(
    STRIPE_SECRET_KEY="sk_test_fixture_not_a_real_key",
    STRIPE_WEBHOOK_SECRET="whsec_fixture_not_a_real_secret",
    STRIPE_CHECKOUT_SUCCESS_URL="https://demo.example.test/payments/return/",
    STRIPE_CHECKOUT_CANCEL_URL="https://demo.example.test/payments/return/",
)
class PaymentWorkflowTests(APITestCase):
    def setUp(self):
        activate_references()
        self.driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(self.driver, vehicle)
        provider, _ = make_capability(report, fuels=[], services=[])
        self.service = stored_request(report, legacy=True, status="completed")
        ServiceRequest.objects.filter(pk=self.service.pk).update(
            accepted_provider=provider,
            final_service_charge=Decimal("1250.50"),
            service_charge_revision=1,
            work_summary="Roadside battery terminal repair.",
        )
        self.service.refresh_from_db()
        self.checkout = reverse("payments:checkout", kwargs={"pk": self.service.pk})
        self.status_url = reverse("payments:status", kwargs={"pk": self.service.pk})
        self.client.force_authenticate(self.driver)

    def _session(self):
        return {
            "id": "cs_test_roadassist_example",
            "url": "https://checkout.stripe.com/c/pay/cs_test_example",
            "expires_at": 2000000000,
        }

    def _create_checkout(self):
        with patch("payments.services.stripe.checkout.Session.create", return_value=self._session()) as create:
            response = self.client.post(self.checkout, {}, format="json")
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(response.data["payment_status"], "pending")
        self.assertEqual(create.call_args.kwargs["line_items"][0]["price_data"]["unit_amount"], 125050)
        self.assertEqual(create.call_args.kwargs["line_items"][0]["price_data"]["currency"], "lkr")
        return PaymentAttempt.objects.get(payment__service_request=self.service)

    def _event(self, attempt, event_id="evt_test_checkout_1", *, event_type="checkout.session.completed", amount=125050, payment_status="paid"):
        return {
            "id": event_id,
            "type": event_type,
            "livemode": False,
            "data": {"object": {
                "id": "cs_test_roadassist_example",
                "currency": "lkr",
                "amount_total": amount,
                "mode": "payment",
                "client_reference_id": str(self.service.pk),
                "payment_status": payment_status,
                "payment_intent": "pi_test_roadassist_one",
                "metadata": {
                    "attempt_key": str(attempt.attempt_key),
                    "service_request_id": str(self.service.pk),
                    "charge_revision": "1",
                },
            }},
        }

    def _send_event(self, data):
        with patch("payments.views.stripe.Webhook.construct_event", return_value=data):
            return self.client.post(
                reverse("payments:webhook"), data=b"signed-test-payload",
                content_type="application/json", HTTP_STRIPE_SIGNATURE="test-signature"
            )

    def test_completed_unpaid_blocks_and_status_is_read_only(self):
        self.assertEqual(get_blocking_request(self.driver).pk, self.service.pk)
        reply = self.client.get(self.status_url)
        self.assertEqual(reply.status_code, 200)
        self.assertEqual(reply.data["payment_status"], "pending")
        self.assertFalse(PaymentRecord.objects.exists())

    def test_checkout_auth_ownership_and_body_rejection(self):
        other, _ = make_driver_vehicle()
        self.client.force_authenticate(other)
        self.assertEqual(self.client.post(self.checkout, {}, format="json").status_code, 404)
        self.client.force_authenticate(make_user("provider"))
        self.assertEqual(self.client.post(self.checkout, {}, format="json").status_code, 403)
        self.client.force_authenticate(self.driver)
        self.assertEqual(self.client.post(self.checkout, {"amount": 1}, format="json").status_code, 409)
        self.assertFalse(PaymentRecord.objects.exists())

    def test_session_reuse_without_a_duplicate_stripe_request(self):
        self._create_checkout()
        with patch("payments.services.stripe.checkout.Session.create") as create:
            reply = self.client.post(self.checkout, {}, format="json")
        self.assertEqual(reply.status_code, 200)
        create.assert_not_called()
        self.assertEqual(PaymentRecord.objects.count(), 1)
        self.assertEqual(PaymentAttempt.objects.count(), 1)

    def test_verified_event_settles_and_unblocks_without_changing_work_status(self):
        attempt = self._create_checkout()
        reply = self._send_event(self._event(attempt))
        self.assertEqual(reply.status_code, 200, reply.data)
        self.assertEqual(self.client.get(self.status_url).data["payment_status"], "paid")
        self.assertIsNone(get_blocking_request(self.driver))
        self.service.refresh_from_db()
        self.assertEqual(self.service.status, "completed")
        payment = PaymentRecord.objects.get(service_request=self.service)
        self.assertEqual(payment.status, "paid")
        self.assertEqual(payment.stripe_payment_intent_id, "pi_test_roadassist_one")
        replay = self._send_event(self._event(attempt))
        self.assertEqual(replay.status_code, 200)
        self.assertEqual(StripeWebhookEvent.objects.count(), 1)
        self.assertEqual(self.client.post(self.checkout, {}, format="json").status_code, 409)

    def test_invalid_signature_and_amount_mismatch_never_settle(self):
        attempt = self._create_checkout()
        with patch("payments.views.stripe.Webhook.construct_event", side_effect=ValueError("invalid")):
            reply = self.client.post(
                reverse("payments:webhook"), data=b"not-a-signature",
                content_type="application/json", HTTP_STRIPE_SIGNATURE="bad"
            )
        self.assertEqual(reply.status_code, 400)
        self.assertEqual(self._send_event(self._event(attempt, amount=1)).status_code, 400)
        self.assertEqual(PaymentRecord.objects.get(service_request=self.service).status, "pending")
        self.assertEqual(StripeWebhookEvent.objects.count(), 0)
        self.assertIsNotNone(get_blocking_request(self.driver))

    def test_open_checkout_failure_does_not_settle_and_reuses_idempotency(self):
        with patch("payments.services.stripe.checkout.Session.create", side_effect=RuntimeError("timeout")):
            reply = self.client.post(self.checkout, {}, format="json")
        self.assertEqual(reply.status_code, 503)
        self.assertEqual(PaymentAttempt.objects.count(), 1)
        self.assertIsNotNone(get_blocking_request(self.driver))
        attempt = PaymentAttempt.objects.get()
        self.assertEqual(attempt.status, "preparing")
        with patch("payments.services.stripe.checkout.Session.create", return_value=self._session()) as create:
            retry = self.client.post(self.checkout, {}, format="json")
        self.assertEqual(retry.status_code, 200)
        self.assertEqual(PaymentAttempt.objects.count(), 1)
        self.assertIn(str(attempt.attempt_key), create.call_args.kwargs["idempotency_key"])

    def test_expired_event_keeps_block_and_permits_explicit_new_attempt(self):
        attempt = self._create_checkout()
        reply = self._send_event(self._event(attempt, event_type="checkout.session.expired", payment_status="unpaid"))
        self.assertEqual(reply.status_code, 200)
        self.assertIsNotNone(get_blocking_request(self.driver))
        with patch("payments.services.stripe.checkout.Session.create", return_value={
            "id": "cs_test_second_checkout",
            "url": "https://checkout.stripe.com/c/pay/second",
            "expires_at": 2000000000,
        }):
            reply = self.client.post(self.checkout, {}, format="json")
        self.assertEqual(reply.status_code, 200)
        self.assertEqual(PaymentAttempt.objects.count(), 2)

    def test_unpaid_checkout_completion_never_marks_request_paid(self):
        attempt = self._create_checkout()
        response = self._send_event(self._event(attempt, payment_status="unpaid"))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(PaymentRecord.objects.get(service_request=self.service).status, "pending")
        self.assertIsNotNone(get_blocking_request(self.driver))
        later = self._event(
            attempt, event_id="evt_test_async_success_2",
            event_type="checkout.session.async_payment_succeeded",
        )
        self.assertEqual(self._send_event(later).status_code, 200)
        self.assertEqual(PaymentRecord.objects.get(service_request=self.service).status, "paid")

    def test_old_expiration_cannot_undo_verified_paid_payment(self):
        attempt = self._create_checkout()
        self.assertEqual(self._send_event(self._event(attempt)).status_code, 200)
        later_expire = self._event(
            attempt, event_id="evt_test_expire_later_3",
            event_type="checkout.session.expired", payment_status="unpaid",
        )
        self.assertEqual(self._send_event(later_expire).status_code, 200)
        self.assertEqual(PaymentRecord.objects.get(service_request=self.service).status, "paid")
        self.assertIsNone(get_blocking_request(self.driver))

    def test_checkout_rejected_before_driver_confirmation(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        unfinished = stored_request(report, legacy=True, status="in_progress")
        self.client.force_authenticate(driver)
        response = self.client.post(
            reverse("payments:checkout", kwargs={"pk": unfinished.pk}), {}, format="json"
        )
        self.assertEqual(response.status_code, 409)
        self.assertFalse(PaymentRecord.objects.filter(service_request=unfinished).exists())
        self.assertIsNotNone(get_blocking_request(driver))

    def test_historical_zero_without_waiver_stays_blocked(self):
        ServiceRequest.objects.filter(pk=self.service.pk).update(
            final_service_charge=Decimal("0.00")
        )
        self.service.refresh_from_db()
        reply = self.client.get(self.status_url)
        self.assertEqual(reply.data["payment_status"], "unavailable")
        self.assertIsNotNone(get_blocking_request(self.driver))
        self.assertEqual(self.client.post(self.checkout, {}, format="json").status_code, 409)

    def test_driver_confirmed_zero_charge_records_auditable_waiver(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        provider, _ = make_capability(report, fuels=[], services=[])
        service = stored_request(report, legacy=True, status="awaiting_driver_confirmation")
        ServiceRequest.objects.filter(pk=service.pk).update(
            accepted_provider=provider,
            final_service_charge=Decimal("0.00"),
            service_charge_revision=1,
            work_summary="Inspection at no charge.",
        )
        result = confirm_driver_completion(
            service.pk, driver,
            reviewed_service_charge="0.00", reviewed_service_charge_revision=1
        )
        self.assertEqual(result.status, "completed")
        self.assertEqual(PaymentRecord.objects.get(service_request=service).status, "no_charge")
        self.assertIsNone(get_blocking_request(driver))


@override_settings(STRIPE_SECRET_KEY="", STRIPE_WEBHOOK_SECRET="")
class UnconfiguredStripeTests(APITestCase):
    def test_missing_stripe_credentials_cannot_initiate_payment(self):
        activate_references()
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        provider, _ = make_capability(report, fuels=[], services=[])
        service = stored_request(report, legacy=True, status="completed")
        ServiceRequest.objects.filter(pk=service.pk).update(
            accepted_provider=provider,
            final_service_charge=Decimal("2000.00"),
            service_charge_revision=1,
            work_summary="Completed work.",
        )
        self.client.force_authenticate(driver)
        response = self.client.post(
            reverse("payments:checkout", kwargs={"pk": service.pk}),
            {}, format="json",
        )
        self.assertEqual(response.status_code, 503)
        self.assertEqual(PaymentRecord.objects.count(), 0)
        self.assertIsNotNone(get_blocking_request(driver))
