from unittest.mock import patch

from django.contrib import admin
from django.contrib.auth.models import Permission
from django.test import TestCase
from django.urls import reverse

from providers.models import ProviderProfile
from providers.services import set_availability
from service_requests.tests import make_capability, make_driver_vehicle, make_legacy_report, make_user


class ProviderApprovalAdminTests(TestCase):
    @classmethod
    def setUpTestData(cls):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        cls.profile, _ = make_capability(
            report, profile_values={"is_verified": False, "is_available": False}
        )
        cls.viewer = make_user("admin")
        cls.approver = make_user("admin")
        cls.root = make_user("admin")
        for user in (cls.viewer, cls.approver, cls.root):
            user.is_staff = True
            user.is_superuser = user == cls.root
            user.save(update_fields=["is_staff", "is_superuser"])
        cls.viewer.user_permissions.add(
            Permission.objects.get(
                content_type__app_label="providers", codename="view_providerprofile"
            )
        )
        cls.approver.user_permissions.add(
            Permission.objects.get(
                content_type__app_label="providers", codename="change_providerprofile"
            )
        )

    def setUp(self):
        self.url = reverse("admin:providers_providerprofile_change", args=[self.profile.pk])

    def test_viewer_may_inspect_but_cannot_approve(self):
        self.client.force_login(self.profile.user)
        self.assertRedirects(
            self.client.get(self.url),
            f"{reverse('admin:login')}?next={self.url}",
            fetch_redirect_response=False,
        )
        self.client.force_login(self.viewer)
        self.assertEqual(self.client.get(self.url).status_code, 200)
        self.assertEqual(
            self.client.post(self.url, {"is_verified": "on", "_save": "Save"}).status_code,
            403,
        )
        self.profile.refresh_from_db()
        self.assertFalse(self.profile.is_verified)

    def test_approver_can_approve_but_cannot_forge_business_or_availability_changes(self):
        self.client.force_login(self.approver)
        page = self.client.get(self.url)
        self.assertEqual(page.status_code, 200)
        self.assertEqual(set(page.context["adminform"].form.fields), {"is_verified"})
        before = ProviderProfile.objects.values().get(pk=self.profile.pk)
        response = self.client.post(self.url, {
            "is_verified": "on",
            "is_available": "on",
            "is_active": "",
            "user": self.approver.pk,
            "business_name": "Forged business",
            "latitude": "33.000000",
            "longitude": "44.000000",
            "service_radius_km": "90",
            "_save": "Save",
        })
        self.assertEqual(response.status_code, 302)
        after = ProviderProfile.objects.values().get(pk=self.profile.pk)
        self.assertEqual(after, {**before, "is_verified": True, "updated_at": after["updated_at"]})

    def test_revocation_turns_off_current_availability(self):
        self.client.force_login(self.approver)
        self.assertEqual(
            self.client.post(self.url, {"is_verified": "on", "_save": "Save"}).status_code,
            302,
        )
        set_availability(self.profile.pk, True)
        self.assertEqual(self.client.post(self.url, {"_save": "Save"}).status_code, 302)
        self.profile.refresh_from_db()
        self.assertFalse(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)

    def test_save_uses_locked_availability_in_both_directions(self):
        ProviderProfile.objects.filter(pk=self.profile.pk).update(is_verified=True)
        self.client.force_login(self.approver)
        model_admin = admin.site.get_model_admin(ProviderProfile)
        for enabled in (True, False):
            with self.subTest(enabled=enabled):
                stale = ProviderProfile.objects.get(pk=self.profile.pk)
                self.assertNotEqual(stale.is_available, enabled)
                set_availability(self.profile.pk, enabled)
                with patch.object(model_admin, "get_object", return_value=stale):
                    response = self.client.post(
                        self.url, {"is_verified": "on", "_save": "Save"}
                    )
                self.assertEqual(response.status_code, 302)
                self.profile.refresh_from_db()
                self.assertEqual(self.profile.is_available, enabled)
                self.assertTrue(self.profile.is_verified)

    def test_material_superuser_edit_requires_a_separate_approval(self):
        ProviderProfile.objects.filter(pk=self.profile.pk).update(is_verified=True)
        set_availability(self.profile.pk, True)
        self.client.force_login(self.root)
        response = self.client.post(self.url, {
            "provider_type": "garage",
            "business_name": "Updated garage",
            "contact_number": self.profile.contact_number,
            "address": self.profile.address,
            "city_or_area": self.profile.city_or_area,
            "latitude": self.profile.latitude,
            "longitude": self.profile.longitude,
            "location_label": self.profile.location_label,
            "service_radius_km": self.profile.service_radius_km,
            "description": self.profile.description,
            "is_active": "on",
            "is_verified": "on",
            "_save": "Save",
        })
        self.assertEqual(response.status_code, 302)
        self.profile.refresh_from_db()
        self.assertEqual(self.profile.business_name, "Updated garage")
        self.assertFalse(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)

    def test_pending_filter_excludes_approved_garages(self):
        self.client.force_login(self.approver)
        url = reverse("admin:providers_providerprofile_changelist")
        response = self.client.get(url, {"garage_approval": "pending"})
        self.assertEqual(response.status_code, 200)
        self.assertIn(self.profile.pk, [obj.pk for obj in response.context["cl"].result_list])
        ProviderProfile.objects.filter(pk=self.profile.pk).update(is_verified=True)
        response = self.client.get(url, {"garage_approval": "pending"})
        self.assertEqual(response.status_code, 200)
        self.assertNotIn(self.profile.pk, [obj.pk for obj in response.context["cl"].result_list])
