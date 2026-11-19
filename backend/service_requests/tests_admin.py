from decimal import Decimal

from django.contrib.auth.models import Permission
from django.test import TestCase
from django.urls import reverse

from payments.models import PaymentAttempt, PaymentRecord, StripeWebhookEvent
from service_requests.models import ServiceRequest
from service_requests.tests import (
    make_capability,
    make_driver_vehicle,
    make_legacy_report,
    make_user,
    pending_offer,
    stored_request,
)


def admin_url(obj, action):
    opts = obj._meta
    args = [obj.pk] if action in {"change", "delete"} else None
    return reverse(f"admin:{opts.app_label}_{opts.model_name}_{action}", args=args)


class WorkflowAuditAdminTests(TestCase):
    @classmethod
    def setUpTestData(cls):
        driver, cls.vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, cls.vehicle)
        provider, capability = make_capability(report)
        cls.request, cls.offer = pending_offer(report, capability, legacy=True)
        cls.history = cls.request.status_history.get()

        payer, vehicle = make_driver_vehicle()
        paid_job = stored_request(
            make_legacy_report(payer, vehicle), legacy=True, status="completed"
        )
        ServiceRequest.objects.filter(pk=paid_job.pk).update(
            accepted_provider=provider,
            final_service_charge=Decimal("1250.50"),
            service_charge_revision=1,
            work_summary="Fictional completed job.",
        )
        cls.payment = PaymentRecord.objects.create(
            service_request=paid_job, amount_minor=125050, service_charge_revision=1
        )
        cls.attempt = PaymentAttempt.objects.create(
            payment=cls.payment,
            status=PaymentAttempt.Status.OPEN,
            checkout_url="https://example.test/hidden-checkout-reference",
            stripe_session_id="cs_test_admin_fixture",
        )
        cls.event = StripeWebhookEvent.objects.create(
            event_id="evt_admin_fixture",
            event_type="checkout.session.expired",
        )
        cls.viewer = make_user("admin")
        cls.root = make_user("admin")
        cls.viewer.is_staff = True
        cls.viewer.save(update_fields=["is_staff"])
        cls.root.is_staff = True
        cls.root.is_superuser = True
        cls.root.save(update_fields=["is_staff", "is_superuser"])

    def cases(self):
        return (
            (self.vehicle, {"make": "Forged make", "is_active": ""}),
            (self.request, {"status": "completed", "final_service_charge": "1.00"}),
            (self.history, {"status": "completed", "note": "Forged history"}),
            (self.offer, {"response_status": "accepted", "offer_number": "2"}),
            (self.payment, {"status": "paid", "amount_minor": "1"}),
            (self.attempt, {"status": "paid", "stripe_session_id": "cs_test_forged"}),
            (self.event, {"event_type": "checkout.session.completed"}),
        )

    def grant(self, obj, *actions):
        opts = obj._meta
        self.viewer.user_permissions.add(*Permission.objects.filter(
            content_type__app_label=opts.app_label,
            content_type__model=opts.model_name,
            codename__in=[f"{action}_{opts.model_name}" for action in actions],
        ))

    def test_audit_view_is_model_scoped_and_checkout_url_is_hidden(self):
        self.client.force_login(self.viewer)
        for obj, _ in self.cases():
            with self.subTest(model=obj._meta.label):
                self.assertEqual(self.client.get(admin_url(obj, "changelist")).status_code, 403)
                self.assertEqual(self.client.get(admin_url(obj, "change")).status_code, 403)
                self.grant(obj, "view")
        self.client.force_login(self.viewer)
        for obj, _ in self.cases():
            with self.subTest(model=obj._meta.label):
                self.assertEqual(self.client.get(admin_url(obj, "changelist")).status_code, 200)
                self.assertEqual(self.client.get(admin_url(obj, "change")).status_code, 200)
        page = self.client.get(admin_url(self.attempt, "change"))
        self.assertNotContains(page, self.attempt.checkout_url)

    def test_payment_change_grant_without_view_does_not_reveal_audit(self):
        for obj in (self.payment, self.attempt, self.event):
            self.grant(obj, "change")
        self.client.force_login(self.viewer)
        for obj in (self.payment, self.attempt, self.event):
            with self.subTest(model=obj._meta.label):
                self.assertEqual(self.client.get(admin_url(obj, "change")).status_code, 403)

    def test_forged_single_and_bulk_writes_leave_audits_unchanged(self):
        for obj, _ in self.cases():
            self.grant(obj, "view", "add", "change", "delete")
        for user in (self.viewer, self.root):
            self.client.force_login(user)
            for obj, forged in self.cases():
                with self.subTest(user=user.username, model=obj._meta.label):
                    manager = type(obj)._default_manager
                    before = list(manager.order_by("pk").values())
                    self.assertEqual(
                        self.client.post(
                            admin_url(obj, "change"), {**forged, "_save": "Save"}
                        ).status_code,
                        403,
                    )
                    self.assertEqual(
                        self.client.post(
                            admin_url(obj, "add"), {**forged, "_save": "Save"}
                        ).status_code,
                        403,
                    )
                    self.assertEqual(
                        self.client.post(admin_url(obj, "delete"), {"post": "yes"}).status_code,
                        403,
                    )
                    listing = self.client.get(admin_url(obj, "changelist"))
                    self.assertNotContains(listing, 'value="delete_selected"', status_code=200)
                    self.client.post(admin_url(obj, "changelist"), {
                        "action": "delete_selected",
                        "_selected_action": [obj.pk],
                        "index": "0",
                        "post": "yes",
                    })
                    self.assertEqual(list(manager.order_by("pk").values()), before)
