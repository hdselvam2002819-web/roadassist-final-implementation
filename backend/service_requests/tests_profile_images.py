"""Regression checks: private account photos only appear after acceptance.

The test uses fictional file-field names and never uploads a real image.
"""

from rest_framework.test import APITestCase

from . import tests as fixtures
from .models import ServiceRequest
from .serializers import ProviderIncomingServiceRequestSerializer


class AcceptedPhotoVisibilityTests(APITestCase):
    def setUp(self):
        fixtures.activate_references()
        self.driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_legacy_report(self.driver, vehicle)
        self.service_request = fixtures.stored_request(report, legacy=True)
        self.provider, _ = fixtures.make_capability(report)
        self.other_provider = fixtures.make_user("provider")

        self.driver.profile_image = "profile_images/driver_test.jpg"
        self.driver.save(update_fields=["profile_image"])
        self.provider.user.profile_image = "profile_images/provider_test.jpg"
        self.provider.user.save(update_fields=["profile_image"])

    def test_driver_does_not_get_provider_identity_before_acceptance(self):
        self.client.force_authenticate(user=self.driver)
        response = self.client.get(
            f"/api/service-requests/{self.service_request.pk}/"
        )
        self.assertEqual(response.status_code, 200)
        self.assertIsNone(response.data["accepted_provider"])

    def test_provider_incoming_summary_does_not_expose_driver(self):
        response = ProviderIncomingServiceRequestSerializer(
            self.service_request
        ).data
        self.assertNotIn("driver", response)
        self.assertNotIn("profile_image", response)
        self.assertNotIn("phone_number", response)

    def test_accepted_accounts_expose_only_the_correct_photo(self):
        ServiceRequest.objects.filter(pk=self.service_request.pk).update(
            accepted_provider=self.provider,
            status="accepted",
        )

        self.client.force_authenticate(user=self.driver)
        response = self.client.get(
            f"/api/service-requests/{self.service_request.pk}/"
        )
        self.assertEqual(response.status_code, 200)
        accepted = response.data["accepted_provider"]
        self.assertIsNotNone(accepted)
        self.assertIn("provider_test.jpg", accepted["profile_image"])
        self.assertNotIn("driver_test.jpg", str(accepted))

        self.client.force_authenticate(user=self.provider.user)
        assigned = self.client.get("/api/service-requests/provider/assigned/")
        self.assertEqual(assigned.status_code, 200)
        self.assertEqual(len(assigned.data), 1)
        self.assertIn("driver_test.jpg", assigned.data[0]["driver"]["profile_image"])
        self.assertNotIn("provider_test.jpg", str(assigned.data[0]["driver"]))

        # A different Provider must not receive this Driver's assigned job.
        self.client.force_authenticate(user=self.other_provider)
        foreign = self.client.get("/api/service-requests/provider/assigned/")
        self.assertEqual(foreign.status_code, 200)
        self.assertEqual(len(foreign.data), 0)
