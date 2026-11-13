from uuid import uuid4

from django.urls import reverse
from rest_framework.test import APITestCase

from diagnostics.models import FaultArea, IssueReport
from matching.models import ProviderMatch
from service_requests import tests as fixtures
from service_requests.models import ServiceRequest


class SkippedTroubleshootingAPITests(APITestCase):
    def setUp(self):
        fixtures.activate_references()
        self.driver, self.vehicle = fixtures.make_driver_vehicle()
        self.client.force_authenticate(user=self.driver)
        self.url = reverse("diagnostics:structured-skip")
        self.submission_id = str(uuid4())

    def _payload(self, **overrides):
        values = {
            "submission_id": self.submission_id,
            "vehicle_id": self.vehicle.pk,
            "category_code": "starting_battery",
            "description": "The vehicle stopped. I want professional assessment.",
        }
        values.update(overrides)
        return values

    def _post(self, data=None):
        return self.client.post(
            self.url,
            self._payload() if data is None else data,
            format="json",
        )

    def test_skip_saves_report_without_faking_safety_answers_or_request(self):
        response = self._post()
        self.assertEqual(response.status_code, 201, response.data)
        self.assertTrue(response.data["persistence_confirmed"])
        self.assertFalse(response.data["replayed"])
        report = IssueReport.objects.get()
        self.assertEqual(report.troubleshooting_status, "skipped")
        self.assertEqual(report.severity_level, "high")
        self.assertIsNone(report.possible_fault_area_id)
        snapshot = report.diagnostic_snapshot
        self.assertEqual(snapshot["primary_decision"]["code"], "SKIPPED")
        self.assertFalse(snapshot["safety_screening_performed"])
        self.assertIsNone(snapshot["answers"])
        self.assertEqual(snapshot["questions"], [])
        self.assertTrue(snapshot["requires_assistance"])
        self.assertFalse(snapshot["driving_safety_confirmed"])
        self.assertTrue(
            snapshot["assistance_requirements"]["requires_general_assessment"]
        )
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_same_uuid_replays_and_changed_payload_conflicts(self):
        first = self._post()
        self.assertEqual(first.status_code, 201, first.data)
        saved_id = first.data["issue_report_id"]
        saved_fingerprint = IssueReport.objects.get(pk=saved_id).submission_fingerprint
        self.vehicle.is_active = False
        self.vehicle.save(update_fields=["is_active"])
        replay = self._post()
        self.assertEqual(replay.status_code, 200, replay.data)
        self.assertTrue(replay.data["replayed"])
        self.assertEqual(replay.data["issue_report_id"], saved_id)
        conflict = self._post(self._payload(description="Changed details"))
        self.assertEqual(conflict.status_code, 409, conflict.data)
        self.assertEqual(conflict.data["code"], "submission_conflict")
        self.assertEqual(IssueReport.objects.count(), 1)
        self.assertEqual(
            IssueReport.objects.get(pk=saved_id).submission_fingerprint,
            saved_fingerprint,
        )

    def test_unknown_or_fabricated_fields_are_rejected(self):
        for extra in (
            {"answers": {"smoke_or_fire": "no"}},
            {"possible_fault_area_id": 1},
            {"severity_level": "low"},
            {"diagnostic_snapshot": {}},
            {"driver_id": self.driver.pk},
        ):
            with self.subTest(extra=extra):
                response = self._post(self._payload(**extra))
                self.assertEqual(response.status_code, 400, response.data)
        self.assertEqual(self._post(self._payload(vehicle_id=True)).status_code, 400)
        self.assertEqual(IssueReport.objects.count(), 0)

    def test_foreign_vehicle_and_non_driver_are_denied(self):
        other_driver, other_vehicle = fixtures.make_driver_vehicle()
        self.assertEqual(
            self._post(self._payload(vehicle_id=other_vehicle.pk)).status_code, 404
        )
        self.client.force_authenticate(user=fixtures.make_user("provider"))
        self.assertEqual(self._post().status_code, 403)
        self.assertEqual(IssueReport.objects.count(), 0)

    def test_skip_integrates_with_general_provider_matching(self):
        saved = self._post()
        self.assertEqual(saved.status_code, 201, saved.data)
        report = IssueReport.objects.get(pk=saved.data["issue_report_id"])
        _, general = fixtures.make_capability(report, fault=None)
        specific = FaultArea.objects.get(
            issue_category=report.issue_category,
            code="low_voltage_starting",
        )
        _, specific_only = fixtures.make_capability(report, fault=specific)

        response = self.client.post(
            reverse("service_requests:driver-request-list-create"),
            {
                "issue_report_id": report.pk,
                "breakdown_address": "Fictional test location",
                "breakdown_latitude": "1.000000",
                "breakdown_longitude": "2.000000",
                "urgency_level": "low",
                "assistance_type": "assessment",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 201, response.data)
        request = ServiceRequest.objects.get()
        self.assertEqual(request.urgency_level, "high")
        self.assertEqual(request.status, "matched")
        self.assertIsNone(request.possible_fault_area_id)
        matches = ProviderMatch.objects.filter(service_request=request)
        self.assertEqual(matches.count(), 1)
        self.assertEqual(matches.get().matched_capability_id, general.pk)
        self.assertNotEqual(matches.get().matched_capability_id, specific_only.pk)
