"""Focused Phase 5D.3 tests; run with: python manage.py test providers.tests_profile_location_edit"""

from decimal import Decimal

from django.contrib.auth import get_user_model
from rest_framework.test import APITestCase

from diagnostics.models import IssueCategory
from .models import ProviderCapability, ProviderProfile


class ProviderGarageEditTests(APITestCase):
    def setUp(self):
        User = get_user_model()
        self.owner = User.objects.create_user(
            username="garage_label_owner",
            email="garage_label_owner@example.com",
            password="TestOnlyPassword123!",
            role="provider",
            is_email_verified=True,
        )
        self.other = User.objects.create_user(
            username="garage_label_other",
            email="garage_label_other@example.com",
            password="TestOnlyPassword123!",
            role="provider",
            is_email_verified=True,
        )
        self.profile = ProviderProfile.objects.create(
            user=self.owner,
            provider_type=ProviderProfile.ProviderType.GARAGE,
            business_name="Fictional Test Garage",
            contact_number="0700000000",
            address="Fictional street, Malabe",
            city_or_area="Malabe",
            service_radius_km=15,
            latitude=Decimal("6.853274"),
            longitude=Decimal("80.032509"),
        )
        category = IssueCategory.objects.create(
            name="Garage edit fixture category",
            is_active=True,
        )
        ProviderCapability.objects.create(
            provider_profile=self.profile,
            issue_category=category,
            vehicle_type="car",
            supported_makes=["toyota"],
            supported_fuel_types=["petrol"],
            assistance_types=["assessment"],
        )
        self.client.force_authenticate(user=self.owner)

    def test_pin_label_round_trips_through_location_and_profile(self):
        response = self.client.patch(
            "/api/providers/location/",
            {
                "latitude": "6.853274",
                "longitude": "80.032509",
                "location_label": "Near Pizza Hut, Malabe (test landmark)",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.data["location_label"], "Near Pizza Hut, Malabe (test landmark)"
        )
        profile = self.client.get("/api/providers/profile/")
        self.assertEqual(profile.status_code, 200)
        self.assertEqual(
            profile.data["location_label"], "Near Pizza Hut, Malabe (test landmark)"
        )
        self.profile.refresh_from_db()
        self.assertEqual(
            self.profile.location_label, "Near Pizza Hut, Malabe (test landmark)"
        )

    def test_moving_pin_without_label_clears_stale_landmark(self):
        self.profile.location_label = "Old landmark"
        self.profile.save(update_fields=["location_label"])
        response = self.client.patch(
            "/api/providers/location/",
            {"latitude": "6.854000", "longitude": "80.033000"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertEqual(self.profile.location_label, "")

    def test_long_location_label_is_rejected_without_changing_pin(self):
        response = self.client.patch(
            "/api/providers/location/",
            {
                "latitude": "6.900000",
                "longitude": "80.000000",
                "location_label": "A" * 201,
            },
            format="json",
        )
        self.assertEqual(response.status_code, 400)
        self.profile.refresh_from_db()
        self.assertEqual(self.profile.latitude, Decimal("6.853274"))
        self.assertEqual(self.profile.longitude, Decimal("80.032509"))

    def test_location_label_cannot_be_forged_through_business_profile_patch(self):
        response = self.client.patch(
            "/api/providers/profile/",
            {
                "location_label": "Forged name",
                "latitude": "7.000000",
                "is_verified": True,
                "is_available": True,
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertEqual(self.profile.location_label, "")
        self.assertEqual(self.profile.latitude, Decimal("6.853274"))
        self.assertFalse(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)

    def test_provider_can_edit_own_business_but_not_someone_elses(self):
        other_profile = ProviderProfile.objects.create(
            user=self.other,
            business_name="Other Test Garage",
            contact_number="0710000000",
            address="Other street",
            city_or_area="Kaduwela",
        )
        response = self.client.patch(
            "/api/providers/profile/",
            {"business_name": "My Edited Garage", "service_radius_km": 25},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        other_profile.refresh_from_db()
        self.assertEqual(self.profile.business_name, "My Edited Garage")
        self.assertEqual(self.profile.service_radius_km, 25)
        self.assertEqual(other_profile.business_name, "Other Test Garage")

    def test_material_business_change_requires_reverification(self):
        self.profile.is_verified = True
        self.profile.is_available = True
        self.profile.save(update_fields=["is_verified", "is_available"])
        response = self.client.patch(
            "/api/providers/profile/",
            {"address": "Updated garage address"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertFalse(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)

    def test_description_edit_keeps_verification(self):
        self.profile.is_verified = True
        self.profile.is_available = True
        self.profile.save(update_fields=["is_verified", "is_available"])
        response = self.client.patch(
            "/api/providers/profile/",
            {"description": "New optional notes"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_moving_verified_pin_requires_reverification(self):
        self.profile.is_verified = True
        self.profile.is_available = True
        self.profile.save(update_fields=["is_verified", "is_available"])
        response = self.client.patch(
            "/api/providers/location/",
            {
                "latitude": "6.854100",
                "longitude": "80.033100",
                "location_label": "New pin",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertFalse(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)

    def test_only_renaming_landmark_keeps_verification(self):
        self.profile.is_verified = True
        self.profile.is_available = True
        self.profile.save(update_fields=["is_verified", "is_available"])
        response = self.client.patch(
            "/api/providers/location/",
            {
                "latitude": "6.853274",
                "longitude": "80.032509",
                "location_label": "New display text",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_other_role_cannot_patch_garage(self):
        driver = get_user_model().objects.create_user(
            username="garage_label_driver",
            email="garage_label_driver@example.com",
            password="TestOnlyPassword123!",
            role="driver",
            is_email_verified=True,
        )
        self.client.force_authenticate(user=driver)
        response = self.client.patch(
            "/api/providers/profile/",
            {"business_name": "Unauthorized"},
            format="json",
        )
        self.assertEqual(response.status_code, 403)
        self.profile.refresh_from_db()
        self.assertEqual(self.profile.business_name, "Fictional Test Garage")
