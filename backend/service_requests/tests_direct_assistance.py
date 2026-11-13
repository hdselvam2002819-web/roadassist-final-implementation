"""API regression tests for direct assistance after skipped troubleshooting.

These tests do not mutate production reference data and use Django's isolated
 test database. They deliberately use the real skip and assistance endpoints.
"""

from decimal import Decimal
from uuid import uuid4

from django.urls import reverse
from rest_framework.test import APITestCase

from diagnostics.models import FaultArea, IssueReport
from matching.models import ProviderMatch
from providers.models import ProviderCapability
from service_requests import tests as fixtures
from service_requests.models import ServiceRequest
from service_requests.serializers import ServiceRequestCreateSerializer


class SkippedAssistanceWorkflowTests(APITestCase):
    def setUp(self):
        fixtures.activate_references()
        self.driver, self.vehicle = fixtures.make_driver_vehicle()
        self.skip_url = reverse("diagnostics:structured-skip")
        self.request_url = reverse("service_requests:driver-request-list-create")
        self.client.force_authenticate(user=self.driver)

    def _skip_report(self):
        response = self.client.post(
            self.skip_url,
            {
                "submission_id": str(uuid4()),
                "vehicle_id": self.vehicle.pk,
                "category_code": "starting_battery",
                "description": "Vehicle stopped; no troubleshooting was attempted.",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 201, response.data)
        return IssueReport.objects.get(pk=response.data["issue_report_id"])

    def _request_assistance(self, report, **overrides):
        payload = {
            "issue_report_id": report.pk,
            "breakdown_address": "Fictional roadside test location",
            "breakdown_latitude": "1.000000",
            "breakdown_longitude": "2.000000",
            "urgency_level": "low",
            "assistance_type": "assessment",
            "driver_notes": "Please bring general assessment equipment.",
        }
        payload.update(overrides)
        return self.client.post(self.request_url, payload, format="json")

    def test_provider_receives_skipped_status_and_can_accept_general_offer(self):
        report = self._skip_report()
        provider, general = fixtures.make_capability(report, fault=None)

        created = self._request_assistance(report)
        self.assertEqual(created.status_code, 201, created.data)
        self.assertEqual(created.data["match_count"], 1)
        request = ServiceRequest.objects.get(pk=created.data["service_request"]["id"])
        self.assertEqual(request.status, ServiceRequest.Status.MATCHED)
        self.assertEqual(request.urgency_level, "high")
        self.assertEqual(request.assistance_type, "assessment")
        self.assertIsNone(request.possible_fault_area_id)

        match = ProviderMatch.objects.get(service_request=request)
        self.assertEqual(match.matched_capability_id, general.pk)

        self.client.force_authenticate(user=provider.user)
        incoming = self.client.get(reverse("service_requests:provider-incoming"))
        self.assertEqual(incoming.status_code, 200, incoming.data)
        offers = (
            incoming.data["results"]
            if isinstance(incoming.data, dict)
            else incoming.data
        )
        self.assertEqual(len(offers), 1)
        incoming_request = offers[0]["service_request"]
        self.assertEqual(
            incoming_request["issue_report"]["troubleshooting_status"], "skipped"
        )
        self.assertEqual(
            incoming_request["issue_report"]["description"], report.description
        )
        self.assertIsNone(incoming_request["possible_fault_area"])
        self.assertEqual(
            incoming_request["driver_notes"],
            "Please bring general assessment equipment.",
        )

        accepted = self.client.post(
            reverse(
                "service_requests:provider-match-accept", kwargs={"match_id": match.pk}
            )
        )
        self.assertEqual(accepted.status_code, 200, accepted.data)
        request.refresh_from_db()
        self.assertEqual(request.status, ServiceRequest.Status.ACCEPTED)
        self.assertEqual(request.accepted_provider_id, provider.pk)

    def test_acceptance_rechecks_active_declared_capability(self):
        report = self._skip_report()
        provider, general = fixtures.make_capability(report, fault=None)
        created = self._request_assistance(report)
        self.assertEqual(created.status_code, 201, created.data)
        match = ProviderMatch.objects.get()

        ProviderCapability.objects.filter(pk=general.pk).update(is_active=False)
        self.client.force_authenticate(user=provider.user)
        rejected = self.client.post(
            reverse(
                "service_requests:provider-match-accept", kwargs={"match_id": match.pk}
            )
        )
        self.assertEqual(rejected.status_code, 409, rejected.data)
        request = ServiceRequest.objects.get(pk=created.data["service_request"]["id"])
        self.assertEqual(request.status, ServiceRequest.Status.MATCHED)
        self.assertIsNone(request.accepted_provider_id)

    def test_recovery_requires_recovery_declaration_not_only_assessment(self):
        report = self._skip_report()
        _, assessment = fixtures.make_capability(
            report, fault=None, services=["assessment"]
        )
        _, recovery = fixtures.make_capability(
            report, fault=None, services=["recovery"]
        )
        created = self._request_assistance(report, assistance_type="recovery")
        self.assertEqual(created.status_code, 201, created.data)
        self.assertEqual(created.data["match_count"], 1)
        request = ServiceRequest.objects.get()
        self.assertEqual(request.assistance_type, "recovery")
        self.assertEqual(request.urgency_level, "high")
        match = ProviderMatch.objects.get(service_request=request)
        self.assertEqual(match.matched_capability_id, recovery.pk)
        self.assertNotEqual(match.matched_capability_id, assessment.pk)

    def test_specific_only_capability_does_not_claim_unknown_fault(self):
        report = self._skip_report()
        specific = FaultArea.objects.get(
            issue_category=report.issue_category,
            code="low_voltage_starting",
        )
        fixtures.make_capability(report, fault=specific)
        created = self._request_assistance(report)
        self.assertEqual(created.status_code, 201, created.data)
        self.assertEqual(created.data["match_count"], 0)
        request = ServiceRequest.objects.get()
        self.assertEqual(request.status, ServiceRequest.Status.REQUESTED)
        self.assertFalse(ProviderMatch.objects.filter(service_request=request).exists())

    def test_new_skipped_report_cannot_create_second_active_request(self):
        first = self._skip_report()
        created = self._request_assistance(first)
        self.assertEqual(created.status_code, 201, created.data)
        second = self._skip_report()
        self.assertFalse(second.assistance_requested)
        denied = self._request_assistance(second)
        self.assertEqual(denied.status_code, 400, denied.data)
        self.assertEqual(ServiceRequest.objects.count(), 1)
        second.refresh_from_db()
        self.assertFalse(second.assistance_requested)

    def test_reposting_the_same_report_does_not_create_duplicate_request(self):
        report = self._skip_report()
        created = self._request_assistance(report)
        self.assertEqual(created.status_code, 201, created.data)
        again = self._request_assistance(report)
        self.assertEqual(again.status_code, 400, again.data)
        self.assertEqual(ServiceRequest.objects.count(), 1)

    def test_place_label_persists_separately_and_is_returned(self):
        report = self._skip_report()
        created = self._request_assistance(
            report,
            breakdown_place_label="  Fixture searched place  ",
        )
        self.assertEqual(created.status_code, 201, created.data)

        request_id = created.data["service_request"]["id"]
        saved = ServiceRequest.objects.get(pk=request_id)

        self.assertEqual(
            saved.breakdown_place_label,
            "Fixture searched place",
        )
        self.assertEqual(
            saved.breakdown_address,
            "Fictional roadside test location",
        )
        self.assertEqual(
            saved.breakdown_latitude,
            Decimal("1.000000"),
        )
        self.assertEqual(
            saved.breakdown_longitude,
            Decimal("2.000000"),
        )
        self.assertEqual(
            created.data["service_request"]["breakdown_place_label"],
            "Fixture searched place",
        )

        detail_url = reverse(
            "service_requests:driver-request-detail",
            kwargs={"pk": request_id},
        )

        detail = self.client.get(detail_url)
        self.assertEqual(detail.status_code, 200, detail.data)
        self.assertEqual(
            detail.data["breakdown_place_label"],
            "Fixture searched place",
        )

        listed = self.client.get(self.request_url)
        self.assertEqual(listed.status_code, 200, listed.data)
        self.assertEqual(
            listed.data[0]["breakdown_place_label"],
            "Fixture searched place",
        )

        self.assertEqual(
            ServiceRequest.objects.count(),
            1,
        )

        other_driver, _ = fixtures.make_driver_vehicle()
        self.client.force_authenticate(user=other_driver)

        self.assertEqual(
            self.client.get(detail_url).status_code,
            404,
        )

    def test_optional_label_validation_and_defaults(self):
        base = {
            "issue_report_id": 1,
            "breakdown_latitude": "1.000000",
            "breakdown_longitude": "2.000000",
            "assistance_type": "assessment",
        }

        for extra in (
            {},
            {"breakdown_place_label": None},
            {"breakdown_place_label": ""},
            {"breakdown_place_label": "   "},
        ):
            with self.subTest(extra=extra):
                serializer = ServiceRequestCreateSerializer(
                    data={**base, **extra}
                )
                self.assertTrue(
                    serializer.is_valid(),
                    serializer.errors,
                )
                self.assertIsNone(
                    serializer.validated_data["breakdown_place_label"]
                )

        valid = ServiceRequestCreateSerializer(
            data={
                **base,
                "breakdown_place_label": "x" * 500,
            }
        )

        self.assertTrue(valid.is_valid(), valid.errors)

        for value in (
            123,
            False,
            [],
            {},
            "x" * 501,
            "Place\nRoad",
            "Place\tRoad",
            "Place\u2028Road",
        ):
            with self.subTest(
                value_type=type(value).__name__
            ):
                serializer = ServiceRequestCreateSerializer(
                    data={
                        **base,
                        "breakdown_place_label": value,
                    }
                )
                self.assertFalse(serializer.is_valid())
                self.assertIn(
                    "breakdown_place_label",
                    serializer.errors,
                )

    def test_old_client_omitting_label_remains_compatible(self):
        report = self._skip_report()
        created = self._request_assistance(report)

        self.assertEqual(
            created.status_code,
            201,
            created.data,
        )

        saved = ServiceRequest.objects.get(
            pk=created.data["service_request"]["id"]
        )

        self.assertIsNone(saved.breakdown_place_label)
        self.assertIsNone(
            created.data["service_request"]["breakdown_place_label"]
        )
