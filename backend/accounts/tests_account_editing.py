"""Phase 5E regression tests for verified Driver/Provider account editing."""

import re
from datetime import timedelta
from unittest.mock import patch

from django.contrib.auth import get_user_model
from django.core import mail
from django.test import override_settings
from django.utils import timezone
from rest_framework.test import APITestCase
from rest_framework.exceptions import AuthenticationFailed

from .email_utils import EmailDeliveryError
from .models import PendingEmailChange
from .serializers import LoginSerializer

User = get_user_model()
ACCOUNT = "/api/auth/account-details/"
EMAIL_REQUEST = "/api/auth/email-change/request/"
EMAIL_CONFIRM = "/api/auth/email-change/confirm/"


@override_settings(
    EMAIL_BACKEND="django.core.mail.backends.locmem.EmailBackend",
    DEFAULT_FROM_EMAIL="no-reply@roadassist.test",
)
class AccountEditingTests(APITestCase):
    def setUp(self):
        self.user = User.objects.create_user(
            username="driver-test",
            email="old@example.com",
            password="ExistingStrongPass123!",
            role=User.Role.DRIVER,
            phone_number="0771234567",
            is_email_verified=True,
            first_name="Old",
            last_name="Name",
        )
        self.client.force_authenticate(user=self.user)

    def _request(self, email="new@example.com", password="ExistingStrongPass123!"):
        return self.client.post(
            EMAIL_REQUEST,
            {
                "new_email": email,
                "current_password": password,
            },
            format="json",
        )

    def _email_code(self):
        match = re.search(r"(?m)^([0-9]{8})$", mail.outbox[-1].body)
        self.assertIsNotNone(match)
        return match.group(1)

    def test_driver_can_edit_username_and_phone_without_changing_identity(self):
        old_id = self.user.pk
        response = self.client.patch(
            ACCOUNT,
            {
                "username": "  updated-driver  ",
                "phone_number": " 0712345678 ",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.data["details"]["username"], "updated-driver")
        self.user.refresh_from_db()
        self.assertEqual(self.user.pk, old_id)
        self.assertEqual(self.user.username, "updated-driver")
        self.assertEqual(self.user.phone_number, "0712345678")
        self.assertEqual(self.user.email, "old@example.com")
        self.assertTrue(self.user.is_email_verified)
        self.assertEqual(self.user.first_name, "Old")
        self.assertEqual(self.user.last_name, "Name")

    def test_profile_rejects_role_email_and_legacy_name_fields(self):
        for name, value in [
            ("role", "admin"),
            ("first_name", "other"),
            ("last_name", "other"),
            ("email", "wrong@example.com"),
            ("id", 999),
        ]:
            response = self.client.patch(ACCOUNT, {name: value}, format="json")
            self.assertEqual(response.status_code, 400, name)
        self.user.refresh_from_db()
        self.assertEqual(self.user.role, User.Role.DRIVER)
        self.assertEqual(self.user.email, "old@example.com")
        self.assertEqual(self.user.username, "driver-test")

    def test_username_duplicate_is_rejected_case_insensitively(self):
        User.objects.create_user(
            username="OtherDriver",
            email="other@example.com",
            password="OtherStrongPass123!",
            role=User.Role.DRIVER,
            phone_number="0772222222",
            is_email_verified=True,
        )
        response = self.client.patch(
            ACCOUNT,
            {"username": "otherdriver"},
            format="json",
        )
        self.assertEqual(response.status_code, 400)
        self.user.refresh_from_db()
        self.assertEqual(self.user.username, "driver-test")

    def test_username_cannot_be_blank_or_invalid(self):
        for username in ["  ", "not valid name", "bad/name"]:
            response = self.client.patch(
                ACCOUNT,
                {"username": username},
                format="json",
            )
            self.assertEqual(response.status_code, 400)
        self.user.refresh_from_db()
        self.assertEqual(self.user.username, "driver-test")

    def test_case_only_change_to_own_username_is_allowed(self):
        response = self.client.patch(
            ACCOUNT,
            {"username": "DRIVER-TEST"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.user.refresh_from_db()
        self.assertEqual(self.user.username, "DRIVER-TEST")

    def test_profile_rejects_empty_phone(self):
        response = self.client.patch(
            ACCOUNT,
            {"phone_number": "   "},
            format="json",
        )
        self.assertEqual(response.status_code, 400)

    def test_unverified_user_cannot_edit_or_request_email_change(self):
        self.user.is_email_verified = False
        self.user.save(update_fields=["is_email_verified"])
        self.assertEqual(self.client.get(ACCOUNT).status_code, 403)
        self.assertEqual(self._request().status_code, 403)
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": "12345678"},
                format="json",
            ).status_code,
            403,
        )

    def test_admin_cannot_edit_through_driver_provider_routes(self):
        self.user.role = User.Role.ADMIN
        self.user.save(update_fields=["role"])
        self.assertEqual(self.client.get(ACCOUNT).status_code, 403)
        self.assertEqual(self._request().status_code, 403)

    def test_provider_can_edit_details_and_request_email_change(self):
        self.user.role = User.Role.PROVIDER
        self.user.save(update_fields=["role"])
        self.assertEqual(
            self.client.patch(
                ACCOUNT,
                {"username": "provider-new", "phone_number": "0777777777"},
                format="json",
            ).status_code,
            200,
        )
        self.user.refresh_from_db()
        self.assertEqual(self.user.username, "provider-new")
        self.assertEqual(self._request().status_code, 200)

    def test_password_required_and_old_email_unchanged_until_confirmed(self):
        self.assertEqual(self._request(password="wrong").status_code, 400)
        self.assertEqual(len(mail.outbox), 0)
        self.assertEqual(self._request().status_code, 200)
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "old@example.com")
        self.assertTrue(self.user.is_email_verified)
        self.assertEqual(len(mail.outbox), 1)
        self.assertEqual(mail.outbox[0].to, ["new@example.com"])

    def test_cannot_request_existing_or_same_email(self):
        User.objects.create_user(
            username="other",
            email="reserved@example.com",
            password="Pass123!",
            phone_number="0772222222",
            role=User.Role.DRIVER,
            is_email_verified=True,
        )
        self.assertEqual(self._request(email="OLD@example.com").status_code, 400)
        self.assertEqual(self._request(email="RESERVED@example.com").status_code, 400)

    def test_email_request_cooldown(self):
        self.assertEqual(self._request().status_code, 200)
        self.assertEqual(self._request().status_code, 429)
        self.assertEqual(len(mail.outbox), 1)

    def test_invalid_code_and_attempt_limit(self):
        self.assertEqual(self._request().status_code, 200)
        valid = self._email_code()
        invalid = "00000000" if valid != "00000000" else "11111111"
        for _ in range(5):
            self.assertEqual(
                self.client.post(
                    EMAIL_CONFIRM,
                    {"code": invalid},
                    format="json",
                ).status_code,
                400,
            )
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": valid},
                format="json",
            ).status_code,
            429,
        )
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "old@example.com")

    def test_expired_code_cannot_change_email(self):
        self.assertEqual(self._request().status_code, 200)
        code = self._email_code()
        pending = PendingEmailChange.objects.get(user=self.user)
        pending.requested_at = timezone.now() - timedelta(minutes=16)
        pending.save(update_fields=["requested_at"])
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": code},
                format="json",
            ).status_code,
            400,
        )
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "old@example.com")

    def test_correct_code_changes_same_user_and_is_one_time(self):
        user_id = self.user.pk
        self.assertEqual(self._request().status_code, 200)
        code = self._email_code()
        response = self.client.post(
            EMAIL_CONFIRM,
            {"code": code},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.data["sign_in_again"])
        self.user.refresh_from_db()
        self.assertEqual(self.user.pk, user_id)
        self.assertEqual(self.user.email, "new@example.com")
        self.assertTrue(self.user.is_email_verified)
        self.assertFalse(PendingEmailChange.objects.filter(user=self.user).exists())
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": code},
                format="json",
            ).status_code,
            400,
        )
        old_login = LoginSerializer(
            data={
                "email": "old@example.com",
                "password": "ExistingStrongPass123!",
            }
        )
        with self.assertRaises(AuthenticationFailed):
            old_login.is_valid()
        new_login = LoginSerializer(
            data={
                "email": "new@example.com",
                "password": "ExistingStrongPass123!",
            }
        )
        self.assertTrue(new_login.is_valid(), new_login.errors)

    def test_password_change_invalidates_pending_code(self):
        self.assertEqual(self._request().status_code, 200)
        code = self._email_code()
        self.user.set_password("AnotherStrongPass456!")
        self.user.save(update_fields=["password"])
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": code},
                format="json",
            ).status_code,
            409,
        )
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "old@example.com")

    def test_external_email_change_invalidates_pending_code(self):
        self.assertEqual(self._request().status_code, 200)
        code = self._email_code()
        self.user.email = "external@example.com"
        self.user.save(update_fields=["email"])
        self.assertEqual(
            self.client.post(
                EMAIL_CONFIRM,
                {"code": code},
                format="json",
            ).status_code,
            409,
        )
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "external@example.com")

    def test_delivery_failure_does_not_leave_pending_change(self):
        with patch(
            "accounts.account_editing.deliver_email",
            side_effect=EmailDeliveryError("test"),
        ):
            self.assertEqual(self._request().status_code, 503)
        self.assertFalse(PendingEmailChange.objects.filter(user=self.user).exists())
        self.user.refresh_from_db()
        self.assertEqual(self.user.email, "old@example.com")

    def test_unauthenticated_cannot_access_account_editing(self):
        self.client.force_authenticate(user=None)
        self.assertIn(self.client.get(ACCOUNT).status_code, (401, 403))
        self.assertIn(
            self.client.post(EMAIL_REQUEST, {}, format="json").status_code, (401, 403)
        )
        self.assertIn(
            self.client.post(EMAIL_CONFIRM, {}, format="json").status_code, (401, 403)
        )
