from django.test import SimpleTestCase

from .serializers import AssignedMechanicWriteSerializer


class AssignedMechanicWriteValidationTests(SimpleTestCase):
    def _payload(self, **changes):
        data = {
            "name": "Sample Mechanic",
            "phone": "0771234567",
            "live_location_url": "https://maps.app.goo.gl/AbCd12345",
            "consent_confirmed": True,
        }
        data.update(changes)
        return data

    def test_accepts_complete_consented_google_maps_url(self):
        serializer = AssignedMechanicWriteSerializer(data=self._payload())
        self.assertTrue(serializer.is_valid(), serializer.errors)

    def test_refuses_missing_required_phone(self):
        data = self._payload()
        data.pop("phone")
        serializer = AssignedMechanicWriteSerializer(data=data)
        self.assertFalse(serializer.is_valid())
        self.assertIn("detail", serializer.errors)

    def test_refuses_nonconsensual_share(self):
        serializer = AssignedMechanicWriteSerializer(
            data=self._payload(consent_confirmed=False)
        )
        self.assertFalse(serializer.is_valid())
        self.assertIn("consent_confirmed", serializer.errors)

    def test_refuses_external_lookalike_host(self):
        serializer = AssignedMechanicWriteSerializer(
            data=self._payload(
                live_location_url="https://maps.app.goo.gl.evil.example/location"
            )
        )
        self.assertFalse(serializer.is_valid())
        self.assertIn("live_location_url", serializer.errors)

    def test_refuses_http_link(self):
        serializer = AssignedMechanicWriteSerializer(
            data=self._payload(live_location_url="http://maps.app.goo.gl/AbCd12345")
        )
        self.assertFalse(serializer.is_valid())
        self.assertIn("live_location_url", serializer.errors)

    def test_refuses_invalid_phone(self):
        serializer = AssignedMechanicWriteSerializer(
            data=self._payload(phone="call me")
        )
        self.assertFalse(serializer.is_valid())
        self.assertIn("phone", serializer.errors)


from django.urls import reverse
from rest_framework.test import APITestCase

from . import tests as fixtures
from .models import ServiceRequest
from .services import ServiceWorkflowConflict, transition_provider_status


class AssignedMechanicApiWorkflowTests(APITestCase):
    """Request-level assignment, authorization, and dispatch contract tests."""

    def setUp(self):
        fixtures.activate_references()
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        provider, capability = fixtures.make_capability(report)
        request, match = fixtures.pending_offer(report, capability)
        self.driver = driver
        self.provider = provider
        self.request = request
        self.client.force_authenticate(user=provider.user)
        response = self.client.post(
            reverse(
                "service_requests:provider-match-accept",
                kwargs={"match_id": match.pk},
            ),
            {},
            format="json",
        )
        self.assertEqual(response.status_code, 200, response.data)

    def _url(self):
        return reverse(
            "service_requests:provider-assigned-mechanic",
            kwargs={"pk": self.request.pk},
        )

    def _payload(self, **changes):
        data = {
            "name": "Fictional Assigned Mechanic",
            "phone": "0771234567",
            "live_location_url": "https://maps.app.goo.gl/TestShare45678",
            "consent_confirmed": True,
        }
        data.update(changes)
        return data

    def _save(self, user=None, **changes):
        self.client.force_authenticate(
            user=self.provider.user if user is None else user
        )
        return self.client.patch(self._url(), self._payload(**changes), format="json")

    def _advance(self, new_status):
        self.client.force_authenticate(user=self.provider.user)
        return self.client.patch(
            reverse(
                "service_requests:provider-assigned-status",
                kwargs={"pk": self.request.pk},
            ),
            {"status": new_status},
            format="json",
        )

    def _driver_detail(self, user=None):
        self.client.force_authenticate(user=self.driver if user is None else user)
        return self.client.get(
            reverse(
                "service_requests:driver-request-detail",
                kwargs={"pk": self.request.pk},
            )
        )

    def test_without_assignment_on_the_way_is_rejected_without_side_effects(self):
        before = self.request.status_history.count()
        response = self._advance("on_the_way")
        self.assertEqual(response.status_code, 409, response.data)
        self.assertIn("assigned_mechanic", response.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.status, ServiceRequest.Status.ACCEPTED)
        self.assertEqual(self.request.status_history.count(), before)

    def test_direct_service_cannot_bypass_missing_assignment(self):
        before = self.request.status_history.count()
        with self.assertRaises(ServiceWorkflowConflict):
            transition_provider_status(
                self.request.pk, self.provider.user, "on_the_way"
            )
        self.request.refresh_from_db()
        self.assertEqual(self.request.status, "accepted")
        self.assertEqual(self.request.status_history.count(), before)

    def test_successful_assignment_allows_dispatch_and_returns_confirmation(self):
        before = self.request.status_history.count()
        saved = self._save()
        self.assertEqual(saved.status_code, 200, saved.data)
        self.assertEqual(
            saved.data["message"],
            "Mechanic details saved. The driver will see the updated information in My Requests.",
        )
        self.assertEqual(
            saved.data["service_request"]["assigned_mechanic"]["phone"],
            "0771234567",
        )
        self.request.refresh_from_db()
        self.assertIsNotNone(self.request.assigned_mechanic_consent_confirmed_at)
        self.assertIsNotNone(self.request.assigned_mechanic_updated_at)
        self.assertEqual(self.request.status, "accepted")
        self.assertEqual(self.request.status_history.count(), before)
        progressed = self._advance("on_the_way")
        self.assertEqual(progressed.status_code, 200, progressed.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.status, "on_the_way")
        self.assertEqual(self.request.status_history.count(), before + 1)

    def test_missing_consent_rejected_without_partial_record(self):
        response = self._save(consent_confirmed=False)
        self.assertEqual(response.status_code, 400, response.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.assigned_mechanic_name, "")
        self.assertIsNone(self.request.assigned_mechanic_consent_confirmed_at)

    def test_missing_phone_rejected_without_partial_record(self):
        self.client.force_authenticate(user=self.provider.user)
        payload = self._payload()
        del payload["phone"]
        response = self.client.patch(self._url(), payload, format="json")
        self.assertEqual(response.status_code, 400, response.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.assigned_mechanic_name, "")

    def test_unauthorized_users_cannot_save_or_view_other_drivers_job(self):
        foreign_provider = fixtures.make_user("provider")
        foreign_driver = fixtures.make_user("driver")
        self.assertEqual(self._save(user=foreign_provider).status_code, 404)
        self.assertEqual(self._save(user=self.driver).status_code, 403)
        self.assertEqual(self._save(user=fixtures.make_user("admin")).status_code, 403)
        self.assertEqual(self._driver_detail(foreign_driver).status_code, 404)
        self.request.refresh_from_db()
        self.assertEqual(self.request.assigned_mechanic_name, "")

    def test_driver_link_visible_only_while_on_the_way(self):
        self.assertEqual(self._save().status_code, 200)
        before_departure = self._driver_detail()
        self.assertEqual(before_departure.status_code, 200, before_departure.data)
        info = before_departure.data["assigned_mechanic"]
        self.assertEqual(info["name"], "Fictional Assigned Mechanic")
        self.assertEqual(info["phone"], "0771234567")
        self.assertIsNone(info["live_location_url"])

        self.assertEqual(self._advance("on_the_way").status_code, 200)
        travelling = self._driver_detail()
        self.assertEqual(travelling.status_code, 200, travelling.data)
        self.assertEqual(
            travelling.data["assigned_mechanic"]["live_location_url"],
            "https://maps.app.goo.gl/TestShare45678",
        )

        self.assertEqual(self._advance("arrived").status_code, 200)
        arrived = self._driver_detail()
        self.assertEqual(arrived.status_code, 200, arrived.data)
        self.assertIsNone(arrived.data["assigned_mechanic"]["live_location_url"])
        self.assertEqual(arrived.data["assigned_mechanic"]["phone"], "0771234567")

    def test_edit_refreshes_driver_details_without_changing_status_or_history(self):
        self.assertEqual(self._save().status_code, 200)
        self.assertEqual(self._advance("on_the_way").status_code, 200)
        before = self.request.status_history.count()
        edited = self._save(
            name="Different Fictional Mechanic",
            phone="0777654321",
            live_location_url="https://maps.app.goo.gl/NewShare99999",
        )
        self.assertEqual(edited.status_code, 200, edited.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.status, "on_the_way")
        self.assertEqual(self.request.status_history.count(), before)
        detail = self._driver_detail()
        self.assertEqual(detail.data["assigned_mechanic"]["name"], "Different Fictional Mechanic")
        self.assertEqual(detail.data["assigned_mechanic"]["phone"], "0777654321")
        self.assertEqual(
            detail.data["assigned_mechanic"]["live_location_url"],
            "https://maps.app.goo.gl/NewShare99999",
        )

    def test_driver_requests_list_refresh_shows_edited_assignment(self):
        self.assertEqual(self._save().status_code, 200)
        self.assertEqual(self._advance("on_the_way").status_code, 200)
        self.client.force_authenticate(user=self.driver)
        first = self.client.get(reverse("service_requests:driver-request-list-create"))
        self.assertEqual(first.status_code, 200, first.data)
        initial = next(row for row in first.data if row["id"] == self.request.pk)
        self.assertEqual(initial["assigned_mechanic"]["phone"], "0771234567")

        self.assertEqual(self._save(phone="0777654321").status_code, 200)
        self.client.force_authenticate(user=self.driver)
        updated = self.client.get(reverse("service_requests:driver-request-list-create"))
        self.assertEqual(updated.status_code, 200, updated.data)
        current = next(row for row in updated.data if row["id"] == self.request.pk)
        self.assertEqual(current["assigned_mechanic"]["phone"], "0777654321")

    def test_completed_request_keeps_contact_but_suppresses_tracking_url_for_both_roles(self):
        from .serializers import ProviderAssignedServiceRequestSerializer

        self.assertEqual(self._save().status_code, 200)
        ServiceRequest.objects.filter(pk=self.request.pk).update(
            status=ServiceRequest.Status.COMPLETED
        )
        self.request.refresh_from_db()
        driver_response = self._driver_detail()
        self.assertEqual(driver_response.status_code, 200, driver_response.data)
        driver_contact = driver_response.data["assigned_mechanic"]
        self.assertEqual(driver_contact["name"], "Fictional Assigned Mechanic")
        self.assertEqual(driver_contact["phone"], "0771234567")
        self.assertIsNone(driver_contact["live_location_url"])

        provider_contact = ProviderAssignedServiceRequestSerializer(
            self.request
        ).data["assigned_mechanic"]
        self.assertEqual(provider_contact["name"], "Fictional Assigned Mechanic")
        self.assertEqual(provider_contact["phone"], "0771234567")
        self.assertIsNone(provider_contact["live_location_url"])

    def test_terminal_job_does_not_allow_mechanic_edits(self):
        self.assertEqual(self._save().status_code, 200)
        ServiceRequest.objects.filter(pk=self.request.pk).update(
            status=ServiceRequest.Status.COMPLETED
        )
        response = self._save(phone="0770000111")
        self.assertEqual(response.status_code, 409, response.data)
        self.request.refresh_from_db()
        self.assertEqual(self.request.assigned_mechanic_phone, "0771234567")

    def test_live_share_outage_does_not_block_later_status_steps(self):
        # A valid-format URL need not respond for the backend job lifecycle.
        # No remote request or simulated Google Maps availability is required.
        self.assertEqual(self._save().status_code, 200)
        self.assertEqual(self._advance("on_the_way").status_code, 200)
        self.assertEqual(self._advance("arrived").status_code, 200)
        self.assertEqual(self._advance("in_progress").status_code, 200)
        self.request.refresh_from_db()
        self.assertEqual(self.request.status, "in_progress")
