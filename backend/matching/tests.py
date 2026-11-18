from unittest.mock import patch

from django.core.exceptions import ValidationError
from django.db import transaction
from django.test import override_settings
from django.urls import reverse
from rest_framework.test import APITestCase

from diagnostics.models import FaultArea, IssueCategory
from providers.models import ProviderCapability, ProviderProfile
from service_requests import tests as fixtures
from service_requests.models import RequestStatusHistory, ServiceRequest

from .models import ProviderMatch
from .services import generate_provider_matches


class ProviderMatchingSafetyTests(APITestCase):
    def setUp(self):
        fixtures.activate_references()

    def _accept(self, provider, match):
        self.client.force_authenticate(user=provider.user)
        return self.client.post(
            reverse(
                "service_requests:provider-match-accept",
                kwargs={"match_id": match.pk},
            )
        )

    def test_assessment_filters_actual_declared_capabilities(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        request = fixtures.stored_request(report)
        _, winner = fixtures.make_capability(report)

        wrong_category = IssueCategory.objects.get(code="tyres_wheels")
        wrong_fault = FaultArea.objects.get(
            issue_category=report.issue_category,
            code="starter_circuit",
        )

        for options in (
            {"fuels": ["diesel"]},
            {"fuels": []},
            {"services": ["recovery"]},
            {"services": []},
            {"vehicle_type": "motorcycle"},
            {"category": wrong_category, "fault": None},
            {"fault": wrong_fault},
            {"profile_values": {"is_active": False}},
            {"profile_values": {"is_verified": False}},
            {"profile_values": {"is_available": False}},
            {"profile_values": {"latitude": "1.500000"}},
            {"profile_values": {"latitude": None, "longitude": None}},
            {
                "fuels": [],
                "services": [],
                "profile_values": {"provider_type": "towing"},
            },
        ):
            fixtures.make_capability(report, **options)

        _, inactive = fixtures.make_capability(report)
        ProviderCapability.objects.filter(pk=inactive.pk).update(is_active=False)
        provider, _ = fixtures.make_capability(report)
        fixtures.User.objects.filter(pk=provider.user_id).update(is_active=False)
        provider, _ = fixtures.make_capability(report)
        fixtures.User.objects.filter(pk=provider.user_id).update(role="driver")

        matches = generate_provider_matches(request)
        self.assertEqual(
            [match.matched_capability_id for match in matches],
            [winner.pk],
        )
        self.assertEqual(matches[0].rank, 1)
        self.assertEqual(
            ProviderMatch.objects.filter(service_request=request).count(),
            1,
        )

    def test_fuel_and_assessment_recovery_matrix(self):
        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            for mode in ("assessment", "recovery"):
                with self.subTest(fuel=fuel, mode=mode):
                    driver, vehicle = fixtures.make_driver_vehicle(fuel)
                    report = fixtures.make_report(driver, vehicle)

                    # Create the report before this extra savepoint:
                    # its real service uses a durable atomic block.
                    with transaction.atomic():
                        request = fixtures.stored_request(report, mode=mode)
                        _, winner = fixtures.make_capability(
                            report, fuels=[fuel], services=[mode]
                        )
                        fixtures.make_capability(
                            report,
                            fuels=[fuel],
                            services=[
                                "recovery" if mode == "assessment" else "assessment"
                            ],
                        )
                        fixtures.make_capability(
                            report,
                            fuels=["diesel" if fuel != "diesel" else "petrol"],
                            services=[mode],
                        )
                        fixtures.make_capability(report, fuels=[], services=[mode])

                        matches = generate_provider_matches(request)
                        self.assertEqual(
                            [item.matched_capability_id for item in matches],
                            [winner.pk],
                        )
                        self.assertIn(f"declared fuel {fuel}", matches[0].match_reason)
                        self.assertIn(
                            f"declared service {mode}",
                            matches[0].match_reason,
                        )

                        # Remove this subcase's providers/requests, not the
                        # canonical data. Failure also rolls back the block.
                        transaction.set_rollback(True)

    def test_emergency_override_and_multiple_warnings(self):
        for kind in ("emergency", "multi"):
            with self.subTest(kind=kind):
                driver, vehicle = fixtures.make_driver_vehicle()
                report = fixtures.make_report(driver, vehicle, kind)

                self.assertEqual(report.issue_category.code, "brakes_steering")
                self.assertEqual(report.possible_fault_area.code, "braking_system")
                if kind == "multi":
                    self.assertEqual(
                        {
                            item["category_code"]
                            for item in report.diagnostic_snapshot[
                                "triggered_safety_decisions"
                            ]
                        },
                        {"brakes_steering", "cooling_overheating"},
                    )

                with transaction.atomic():
                    request = fixtures.stored_request(report)
                    _, winner = fixtures.make_capability(report, emergency=True)
                    fixtures.make_capability(report, emergency=False)
                    fixtures.make_capability(
                        report,
                        emergency=True,
                        category=IssueCategory.objects.get(code="starting_battery"),
                        fault=None,
                    )

                    matches = generate_provider_matches(request)
                    self.assertEqual(matches, [])
                    request.refresh_from_db()
                    self.assertEqual(request.urgency_level, "emergency")
                    self.assertIsNone(request.accepted_provider_id)
                    transaction.set_rollback(True)

    def test_unknown_fault_requires_general_declared_scope(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle, "fallback")
        self.assertIsNone(report.possible_fault_area_id)
        request = fixtures.stored_request(report)

        _, general = fixtures.make_capability(report, fault=None)
        fixtures.make_capability(
            report,
            fault=FaultArea.objects.get(
                issue_category=report.issue_category,
                code="low_voltage_starting",
            ),
        )

        matches = generate_provider_matches(request)
        self.assertEqual(
            [item.matched_capability_id for item in matches],
            [general.pk],
        )

    def test_combined_routine_concerns_require_general_category_capability(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_brakes_steering_report(
            driver, vehicle, braking="yes", steering="yes"
        )
        self.assertEqual(report.diagnostic_snapshot["primary_decision"]["code"], "R16")
        self.assertIsNone(report.possible_fault_area_id)
        request = fixtures.stored_request(report)
        brake_fault = FaultArea.objects.get(
            issue_category=report.issue_category, code="braking_system"
        )
        steering_fault = FaultArea.objects.get(
            issue_category=report.issue_category, code="steering_system"
        )

        fixtures.make_capability(report, fault=brake_fault)
        fixtures.make_capability(report, fault=steering_fault)
        both_provider, brake_cap = fixtures.make_capability(report, fault=brake_fault)
        steering_cap = ProviderCapability(
            provider_profile=both_provider,
            issue_category=report.issue_category,
            fault_area=steering_fault,
            vehicle_type=vehicle.vehicle_type,
            supported_makes=["toyota"],
            supported_fuel_types=[vehicle.fuel_type],
            assistance_types=["assessment"],
            is_active=True,
        )
        steering_cap.full_clean()
        steering_cap.save()

        self.assertEqual(generate_provider_matches(request), [])
        self.assertEqual(
            ProviderMatch.objects.filter(service_request=request).count(), 0
        )

        general_provider, general = fixtures.make_capability(report, fault=None)
        matches = generate_provider_matches(request)
        self.assertEqual(len(matches), 1)
        self.assertEqual(matches[0].provider_profile_id, general_provider.pk)
        self.assertEqual(matches[0].matched_capability_id, general.pk)
        self.assertNotIn(
            brake_cap.pk, [match.matched_capability_id for match in matches]
        )
        self.assertNotIn(
            steering_cap.pk, [match.matched_capability_id for match in matches]
        )

    def test_combined_offer_revalidates_general_scope_at_acceptance(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_brakes_steering_report(
            driver, vehicle, braking="yes", steering="yes"
        )
        provider, general = fixtures.make_capability(report, fault=None)
        request, match = fixtures.pending_offer(report, general)
        brake_fault = FaultArea.objects.get(
            issue_category=report.issue_category, code="braking_system"
        )
        general.fault_area = brake_fault
        general.full_clean()
        general.save(update_fields=["fault_area", "updated_at"])

        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 409, response.data)
        match.refresh_from_db()
        request.refresh_from_db()
        self.assertEqual(match.response_status, "pending")
        self.assertEqual(request.status, "matched")
        self.assertIsNone(request.accepted_provider_id)

    def test_acceptance_revalidates_changed_eligibility(self):
        cases = (
            ("capability_active", 409),
            ("fuel", 409),
            ("service", 409),
            ("vehicle_type", 409),
            ("fault", 409),
            ("make", 409),
            ("account_active", 409),
            ("account_role", 409),
            ("profile_active", 400),
            ("verified", 400),
            ("available", 400),
            ("outside_radius", 409),
            ("smaller_radius", 409),
            ("missing_location", 409),
            ("zero_radius", 409),
        )

        for change, expected in cases:
            with self.subTest(change=change):
                driver, vehicle = fixtures.make_driver_vehicle()
                report = fixtures.make_report(driver, vehicle)

                with transaction.atomic():
                    provider, capability = fixtures.make_capability(
                        report, emergency=True
                    )
                    request, match = fixtures.pending_offer(report, capability)
                    before_history = RequestStatusHistory.objects.filter(
                        service_request=request
                    ).count()

                    if change == "capability_active":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            is_active=False
                        )
                    elif change == "fuel":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            supported_fuel_types=["diesel"]
                        )
                    elif change == "service":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            assistance_types=["recovery"]
                        )
                    elif change == "vehicle_type":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            vehicle_type="suv"
                        )
                    elif change == "fault":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            fault_area=FaultArea.objects.get(
                                issue_category=report.issue_category,
                                code="starter_circuit",
                            )
                        )
                    elif change == "make":
                        ProviderCapability.objects.filter(pk=capability.pk).update(
                            supported_makes=["suzuki"]
                        )
                    elif change == "account_active":
                        fixtures.User.objects.filter(pk=provider.user_id).update(
                            is_active=False
                        )
                    elif change == "account_role":
                        fixtures.User.objects.filter(pk=provider.user_id).update(
                            role="driver"
                        )
                    else:
                        changes = {
                            "profile_active": {"is_active": False},
                            "verified": {"is_verified": False},
                            "available": {"is_available": False},
                            "outside_radius": {"latitude": "1.500000"},
                            "smaller_radius": {
                                "latitude": "1.050000",
                                "service_radius_km": 1,
                            },
                            "missing_location": {
                                "latitude": None,
                                "longitude": None,
                            },
                            "zero_radius": {"service_radius_km": 0},
                        }
                        ProviderProfile.objects.filter(pk=provider.pk).update(
                            **changes[change]
                        )

                    # The fixture retains the authenticated account object
                    # while the service must reload current eligibility.
                    response = self._accept(provider, match)
                    self.assertEqual(response.status_code, expected, response.data)
                    match.refresh_from_db()
                    request.refresh_from_db()
                    self.assertEqual(match.response_status, "pending")
                    self.assertIsNone(match.responded_at)
                    self.assertEqual(request.status, "matched")
                    self.assertIsNone(request.accepted_provider_id)
                    self.assertEqual(
                        RequestStatusHistory.objects.filter(
                            service_request=request
                        ).count(),
                        before_history,
                    )
                    transaction.set_rollback(True)

    def test_acceptance_allows_radius_boundary_and_rejects_duplicate_tap(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        provider, capability = fixtures.make_capability(report)
        request, match = fixtures.pending_offer(report, capability)

        with patch(
            "matching.services.calculate_distance_km",
            return_value=15.0,
        ) as distance:
            response = self._accept(provider, match)
            self.assertEqual(response.status_code, 200, response.data)
            self.assertEqual(distance.call_count, 2)
            distance.assert_any_call(1.0, 2.0, 1.0, 2.0)

        match.refresh_from_db()
        accepted_at = match.responded_at
        history_count = RequestStatusHistory.objects.filter(
            service_request=request
        ).count()

        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 409)
        match.refresh_from_db()
        self.assertEqual(match.responded_at, accepted_at)
        self.assertEqual(
            RequestStatusHistory.objects.filter(service_request=request).count(),
            history_count,
        )

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=False)
    def test_legacy_offer_retains_historical_geography_policy(self):
        driver, vehicle = fixtures.make_driver_vehicle("electric")
        report = fixtures.make_legacy_report(driver, vehicle)
        provider, capability = fixtures.make_capability(report, fuels=[], services=[])
        request, match = fixtures.pending_offer(report, capability, legacy=True)

        ProviderProfile.objects.filter(pk=provider.pk).update(
            latitude="1.500000", service_radius_km=1
        )
        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertIsNone(request.assistance_type)
        self.assertEqual(
            response.data["service_request"]["capability_scope"],
            "legacy_fuel_and_service_scope_unrecorded",
        )

    def test_capability_choices_and_profile_validation_are_preserved(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        provider, capability = fixtures.make_capability(report)

        for field, value in (
            ("supported_fuel_types", ["other"]),
            ("supported_fuel_types", ["petrol", "petrol"]),
            ("supported_fuel_types", {"petrol": True}),
            ("assistance_types", ["rescue"]),
            ("assistance_types", ["recovery", "recovery"]),
        ):
            with self.subTest(field=field, value=value):
                capability.supported_fuel_types = ["petrol"]
                capability.assistance_types = ["assessment"]
                setattr(capability, field, value)
                with self.assertRaises(ValidationError):
                    capability.full_clean()

        originals = {
            "user": provider.user,
            "latitude": provider.latitude,
            "longitude": provider.longitude,
        }
        for bad_fields in (
            {"user": driver},
            {"latitude": None},
        ):
            with self.subTest(profile_fields=tuple(bad_fields)):
                try:
                    for field, value in bad_fields.items():
                        setattr(provider, field, value)
                    with self.assertRaises(ValidationError):
                        provider.full_clean()
                finally:
                    for field, value in originals.items():
                        setattr(provider, field, value)

    def test_other_provider_cannot_accept_an_owned_offer(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        provider, capability = fixtures.make_capability(report)
        request, match = fixtures.pending_offer(report, capability)

        self.client.force_authenticate(user=fixtures.make_user("provider"))
        response = self.client.post(
            reverse(
                "service_requests:provider-match-accept",
                kwargs={"match_id": match.pk},
            )
        )
        self.assertEqual(response.status_code, 404)
        match.refresh_from_db()
        request.refresh_from_db()
        self.assertEqual(match.response_status, "pending")
        self.assertIsNone(request.accepted_provider_id)
