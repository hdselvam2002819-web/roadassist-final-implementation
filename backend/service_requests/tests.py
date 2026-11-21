from datetime import timedelta
from decimal import Decimal
from itertools import count
from unittest.mock import patch
from uuid import UUID

from django.contrib import admin
from django.contrib.auth import get_user_model
from django.core.exceptions import PermissionDenied, ValidationError
from django.db import IntegrityError, OperationalError, transaction
from django.test import override_settings
from django.urls import reverse
from rest_framework.test import APITestCase

from diagnostics.models import FaultArea, IssueCategory, IssueReport
from diagnostics.questionnaire import (
    CATEGORY_LABELS,
    QUESTIONNAIRE_VERSION,
    get_questions,
)
from diagnostics.serializers import StructuredTroubleshootRequestSerializer
from diagnostics.services import submit_structured_diagnostics
from matching.models import ProviderMatch
from providers.models import ProviderCapability, ProviderProfile
from vehicles.models import Vehicle
from .models import RequestStatusHistory, ServiceRequest

User = get_user_model()
_fixture_ids = count(1)
_DEFAULT_FAULT = object()


def activate_references():
    """Called only inside isolated Django database tests."""
    codes = tuple(CATEGORY_LABELS)
    categories = IssueCategory.objects.filter(code__in=codes).update(is_active=True)
    faults = FaultArea.objects.filter(
        issue_category__code__in=codes, code__isnull=False
    ).update(is_active=True)
    if categories != 6 or faults != 19:
        raise AssertionError("Expected migrated canonical reference data.")


def make_user(role="driver"):
    number = next(_fixture_ids)
    return User.objects.create_user(
        username=f"safety_{role}_{number}",
        email=f"safety_{role}_{number}@example.test",
        password=None,
        phone_number="0000000000",
        role=role,
        is_email_verified=True,
    )


def make_driver_vehicle(fuel="petrol"):
    driver = make_user()
    vehicle = Vehicle.objects.create(
        driver=driver,
        registration_number=f"TST-{next(_fixture_ids):05d}",
        make="Toyota",
        model="Test vehicle",
        year=2022,
        vehicle_type="car",
        fuel_type=fuel,
        is_active=True,
    )
    return driver, vehicle


def make_report(driver, vehicle, kind="starting"):
    """Use the real accepted-snapshot path, not fabricated diagnostic JSON."""
    category = "tyres_wheels" if kind == "high" else "starting_battery"
    answers = {
        question.code: "no"
        for question in get_questions(
            category_code=category,
            vehicle_type=vehicle.vehicle_type,
            fuel_type=vehicle.fuel_type,
        )
        if question.safety_critical
    }
    triggers = {
        "emergency": {"braking_loss": "yes"},
        "multi": {"braking_loss": "yes", "overheating": "yes"},
        "fire": {"smoke_or_fire": "yes"},
        "leak": {"suspected_fuel_leak": "yes"},
        "electrical": {"electrical_danger": "yes"},
    }
    if kind in triggers:
        answers = triggers[kind]
    elif kind == "high":
        answers["visible_tyre_damage"] = "yes"
    elif kind == "starting":
        answers["weak_lights"] = "yes"
        answers[
            (
                "ready_failure"
                if vehicle.fuel_type in {"hybrid", "electric"}
                else "starting_clicks"
            )
        ] = "yes"
    elif kind != "fallback":
        raise ValueError("Unknown test report scenario.")

    serializer = StructuredTroubleshootRequestSerializer(
        data={
            "submission_id": str(UUID(int=next(_fixture_ids))),
            "questionnaire_version": QUESTIONNAIRE_VERSION,
            "vehicle_id": vehicle.pk,
            "category_code": category,
            "answers": answers,
            "description": "Fictional previously observed incident.",
        }
    )
    serializer.is_valid(raise_exception=True)
    return submit_structured_diagnostics(
        driver=driver, validated_data=serializer.validated_data
    ).report


def make_brakes_steering_report(driver, vehicle, *, braking, steering):
    """Create a real structured report for routine brake/steering symptoms."""
    category = "brakes_steering"
    answers = {
        question.code: "no"
        for question in get_questions(
            category_code=category,
            vehicle_type=vehicle.vehicle_type,
            fuel_type=vehicle.fuel_type,
        )
        if question.safety_critical
    }
    answers.update(
        {
            "braking_noise_or_vibration": braking,
            "steering_loose_or_vibration": steering,
        }
    )
    serializer = StructuredTroubleshootRequestSerializer(
        data={
            "submission_id": str(UUID(int=next(_fixture_ids))),
            "questionnaire_version": QUESTIONNAIRE_VERSION,
            "vehicle_id": vehicle.pk,
            "category_code": category,
            "answers": answers,
            "description": "Fictional earlier brake and steering observations.",
        }
    )
    serializer.is_valid(raise_exception=True)
    return submit_structured_diagnostics(
        driver=driver, validated_data=serializer.validated_data
    ).report


def make_legacy_report(driver, vehicle):
    category = IssueCategory.objects.create(
        name=f"Safety legacy category {next(_fixture_ids)}",
        code=None,
        is_active=True,
    )
    report = IssueReport(
        driver=driver,
        vehicle=vehicle,
        issue_category=category,
        description="Fictional historical incident.",
        severity_level="medium",
        troubleshooting_status="guidance_shown",
    )
    report.full_clean()
    report.save()
    return report


def make_capability(
    report,
    *,
    fuels=None,
    services=None,
    emergency=False,
    vehicle_type=None,
    category=None,
    fault=_DEFAULT_FAULT,
    profile_values=None,
):
    user = make_user("provider")
    values = {
        "user": user,
        "provider_type": "garage",
        "business_name": f"Fictional provider {next(_fixture_ids)}",
        "contact_number": "0000000000",
        "address": "Fictional test address",
        "city_or_area": "Test area",
        "latitude": "1.000000",
        "longitude": "2.000000",
        "service_radius_km": 15,
        "is_active": True,
        "is_verified": True,
        "is_available": True,
    }
    values.update(profile_values or {})
    provider = ProviderProfile(**values)
    provider.full_clean()
    provider.save()
    capability = ProviderCapability(
        provider_profile=provider,
        issue_category=report.issue_category if category is None else category,
        fault_area=report.possible_fault_area if fault is _DEFAULT_FAULT else fault,
        vehicle_type=(
            report.vehicle.vehicle_type if vehicle_type is None else vehicle_type
        ),
        supported_makes=["toyota"],
        supports_all_makes=False,
        supported_fuel_types=(
            [report.vehicle.fuel_type] if fuels is None else list(fuels)
        ),
        assistance_types=["assessment"] if services is None else list(services),
        can_handle_emergency=emergency,
        is_active=True,
    )
    capability.full_clean()
    capability.save()
    return provider, capability


def stored_request(report, *, legacy=False, status="requested", mode="assessment"):
    """Seed an already-existing request; do not invoke matching."""
    request = ServiceRequest(
        issue_report=report,
        driver=report.driver,
        vehicle=report.vehicle,
        issue_category=report.issue_category,
        possible_fault_area=report.possible_fault_area,
        breakdown_address="Fictional test location",
        breakdown_latitude="1.000000",
        breakdown_longitude="2.000000",
        urgency_level=report.severity_level,
        assistance_type=None if legacy else mode,
        status=status,
    )
    request.full_clean()
    request.save()
    report.assistance_requested = True
    report.troubleshooting_status = "unresolved"
    report.save(
        update_fields=["assistance_requested", "troubleshooting_status", "updated_at"]
    )
    RequestStatusHistory.objects.create(
        service_request=request,
        status=status,
        changed_by=report.driver,
        note="Existing request test fixture.",
    )
    return request


def pending_offer(report, capability, *, legacy=False, mode="assessment"):
    request = stored_request(report, legacy=legacy, status="matched", mode=mode)
    match = ProviderMatch(
        service_request=request,
        provider_profile=capability.provider_profile,
        matched_capability=capability,
        distance_km="0.00",
        match_score="95.00",
        rank=1,
        match_reason="Previously issued test offer.",
    )
    match.full_clean()
    match.save()
    return request, match


class AssistanceWorkflowTests(APITestCase):
    def setUp(self):
        activate_references()
        self.create_url = reverse("service_requests:driver-request-list-create")

    def _post(self, driver, report, **overrides):
        self.client.force_authenticate(user=driver)
        data = {
            "issue_report_id": report.pk,
            "breakdown_address": "Fictional test location",
            "breakdown_latitude": "1.000000",
            "breakdown_longitude": "2.000000",
        }
        data.update(overrides)
        return self.client.post(self.create_url, data, format="json")

    def _created(self, driver, report, **overrides):
        response = self._post(driver, report, **overrides)
        self.assertEqual(response.status_code, 201, response.data)
        return ServiceRequest.objects.get(pk=response.data["service_request"]["id"])

    def _accept(self, provider, match):
        self.client.force_authenticate(user=provider.user)
        return self.client.post(
            reverse(
                "service_requests:provider-match-accept", kwargs={"match_id": match.pk}
            )
        )

    def test_saved_urgency_floors_and_explicit_creation(self):
        cases = (
            ("emergency", None, "emergency"),
            ("emergency", "low", "emergency"),
            ("emergency", "medium", "emergency"),
            ("emergency", "high", "emergency"),
            ("high", "low", "high"),
            ("high", "medium", "high"),
            ("high", "emergency", "emergency"),
            ("starting", "high", "high"),
        )
        for kind, requested, expected in cases:
            with self.subTest(kind=kind, requested=requested):
                driver, vehicle = make_driver_vehicle()
                before = ServiceRequest.objects.count()
                report = make_report(driver, vehicle, kind)
                self.assertEqual(ServiceRequest.objects.count(), before)
                overrides = {} if requested is None else {"urgency_level": requested}
                request = self._created(driver, report, **overrides)
                self.assertEqual(request.urgency_level, expected)
                self.assertEqual(request.assistance_type, "assessment")
                self.assertEqual(request.issue_category_id, report.issue_category_id)
                self.assertEqual(
                    request.possible_fault_area_id, report.possible_fault_area_id
                )
                self.assertEqual(ServiceRequest.objects.count(), before + 1)

    def test_combined_braking_and_steering_request_and_acceptance(self):
        driver, vehicle = make_driver_vehicle()
        report = make_brakes_steering_report(
            driver, vehicle, braking="yes", steering="yes"
        )
        self.assertEqual(report.diagnostic_snapshot["primary_decision"]["code"], "R16")
        self.assertIsNone(report.possible_fault_area_id)
        self.assertTrue(
            report.diagnostic_snapshot["assistance_requirements"][
                "requires_general_assessment"
            ]
        )
        self.assertEqual(ServiceRequest.objects.count(), 0)
        provider, general = make_capability(report, fault=None)
        request = self._created(driver, report, urgency_level="low")
        self.assertEqual(request.urgency_level, "high")
        self.assertEqual(request.status, ServiceRequest.Status.MATCHED)
        self.assertIsNone(request.possible_fault_area_id)
        match = ProviderMatch.objects.get(service_request=request)
        self.assertEqual(match.matched_capability_id, general.pk)
        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.status, ServiceRequest.Status.ACCEPTED)
        self.assertEqual(request.accepted_provider_id, provider.pk)

    def test_ineligible_reports_and_ownership_are_rejected(self):
        for case in (
            "foreign_report",
            "vehicle_owner",
            "inactive",
            "resolved",
            "not_started",
        ):
            with self.subTest(case=case):
                driver, vehicle = make_driver_vehicle()
                report = make_report(driver, vehicle)
                actor = driver
                if case == "foreign_report":
                    actor = make_user()
                elif case == "vehicle_owner":
                    Vehicle.objects.filter(pk=vehicle.pk).update(driver=make_user())
                elif case == "inactive":
                    Vehicle.objects.filter(pk=vehicle.pk).update(is_active=False)
                elif case == "resolved":
                    IssueReport.objects.filter(pk=report.pk).update(
                        is_resolved=True, troubleshooting_status="resolved"
                    )
                else:
                    IssueReport.objects.filter(pk=report.pk).update(
                        troubleshooting_status="not_started"
                    )
                response = self._post(actor, report)
                self.assertEqual(response.status_code, 400, response.data)
                self.assertEqual(ServiceRequest.objects.count(), 0)
                self.assertEqual(RequestStatusHistory.objects.count(), 0)

    def test_duplicate_and_active_requests_remain_blocked(self):
        for same_report in (True, False):
            with self.subTest(same_report=same_report):
                driver, vehicle = make_driver_vehicle()
                original = make_report(driver, vehicle)
                stored_request(original)
                target = original if same_report else make_report(driver, vehicle)
                before_requests = ServiceRequest.objects.count()
                before_history = RequestStatusHistory.objects.count()
                response = self._post(driver, target)
                self.assertEqual(response.status_code, 400, response.data)
                self.assertEqual(ServiceRequest.objects.count(), before_requests)
                self.assertEqual(RequestStatusHistory.objects.count(), before_history)
                if not same_report:
                    target.refresh_from_db()
                    self.assertFalse(target.assistance_requested)

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=True)
    def test_transition_legacy_creation_records_unverified_scope(self):
        for fuel in ("hybrid", "electric"):
            with self.subTest(fuel=fuel):
                driver, vehicle = make_driver_vehicle(fuel)
                report = make_legacy_report(driver, vehicle)
                _, capability = make_capability(report, fuels=[], services=[])
                request = self._created(driver, report)
                self.assertIsNone(request.assistance_type)
                self.assertEqual(
                    request.capability_scope, "legacy_fuel_and_service_scope_unrecorded"
                )
                match = ProviderMatch.objects.get(service_request=request)
                self.assertEqual(match.matched_capability_id, capability.pk)
                self.assertIn("legacy", match.match_reason.lower())
                self.assertNotIn("declared fuel", match.match_reason)
                self.assertNotIn("declared service", match.match_reason)

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=False)
    def test_cutover_blocks_new_legacy_without_disabling_existing_offer(self):
        driver, vehicle = make_driver_vehicle("electric")
        report = make_legacy_report(driver, vehicle)
        response = self._post(driver, report)
        self.assertEqual(response.status_code, 409, response.data)
        self.assertEqual(ServiceRequest.objects.count(), 0)
        response = self.client.post(
            reverse("diagnostics:troubleshoot"),
            {
                "vehicle_id": vehicle.pk,
                "issue_category_id": report.issue_category_id,
                "description": "Fictional prior observation.",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 410)
        provider, capability = make_capability(report, fuels=[], services=[])
        request, match = pending_offer(report, capability, legacy=True)
        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.status, "accepted")
        self.assertIsNone(request.assistance_type)

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=False)
    def test_legacy_archiving_progress_and_completed_block(self):
        driver, vehicle = make_driver_vehicle("hybrid")
        report = make_legacy_report(driver, vehicle)
        provider, capability = make_capability(report, fuels=[], services=[])
        request, match = pending_offer(report, capability, legacy=True)
        self.client.force_authenticate(user=driver)
        vehicle_url = reverse("vehicles:vehicle-detail", kwargs={"pk": vehicle.pk})
        response = self.client.patch(vehicle_url, {"is_active": False}, format="json")
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(self._accept(provider, match).status_code, 200)

        # Availability changes after acceptance must not stop assigned work.
        ProviderProfile.objects.filter(pk=provider.pk).update(is_available=False)
        status_url = reverse(
            "service_requests:provider-assigned-status", kwargs={"pk": request.pk}
        )
        # Preserve this legacy-job progression test by meeting the new dispatch
        # precondition using the real API, even after the garage goes unavailable.
        assignment_response = self.client.patch(
            reverse(
                "service_requests:provider-assigned-mechanic",
                kwargs={"pk": request.pk},
            ),
            {
                "name": "Fictional Legacy-Job Mechanic",
                "phone": "0771234567",
                "live_location_url": "https://maps.app.goo.gl/LegacyJob456",
                "consent_confirmed": True,
            },
            format="json",
        )
        self.assertEqual(
            assignment_response.status_code, 200, assignment_response.data
        )
        for request_status in (
            "on_the_way",
            "arrived",
            "in_progress",
            "awaiting_driver_confirmation",
        ):
            payload = {"status": request_status}
            if request_status == "awaiting_driver_confirmation":
                payload.update(
                    final_service_charge="1500.00",
                    work_summary="Completed the historical job.",
                )
            response = self.client.patch(status_url, payload, format="json")
            self.assertEqual(response.status_code, 200, response.data)

        self.client.force_authenticate(user=driver)
        response = self.client.post(
            reverse(
                "service_requests:driver-confirm-completion", kwargs={"pk": request.pk}
            ),
            {
                "reviewed_service_charge": "1500.00",
                "reviewed_service_charge_revision": 1,
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.status, "completed")
        self.assertIsNone(request.assistance_type)
        response = self.client.patch(vehicle_url, {"is_active": True}, format="json")
        self.assertEqual(response.status_code, 200)
        vehicle.refresh_from_db()
        next_report = make_report(driver, vehicle)
        before = ServiceRequest.objects.count()
        response = self._post(driver, next_report)
        self.assertEqual(response.status_code, 400)
        self.assertIn("payment", str(response.data).lower())
        self.assertEqual(ServiceRequest.objects.count(), before)

    def test_vehicle_details_are_locked_but_archiving_allows_acceptance(self):
        driver, vehicle = make_driver_vehicle()
        report = make_report(driver, vehicle)
        provider, capability = make_capability(report)
        request, match = pending_offer(report, capability)
        self.client.force_authenticate(user=driver)
        url = reverse("vehicles:vehicle-detail", kwargs={"pk": vehicle.pk})
        changes = {
            "registration_number": "OTHER-999",
            "make": "Another make",
            "model": "Another model",
            "year": 2021,
            "vehicle_type": "suv",
            "fuel_type": "electric",
        }
        original = {field: getattr(vehicle, field) for field in changes}
        for field, value in changes.items():
            with self.subTest(field=field):
                response = self.client.patch(url, {field: value}, format="json")
                self.assertEqual(response.status_code, 400, response.data)
                vehicle.refresh_from_db()
                self.assertEqual(getattr(vehicle, field), original[field])
        response = self.client.patch(url, {"is_active": False}, format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(self._accept(provider, match).status_code, 200)
        request.refresh_from_db()
        self.assertEqual(request.status, "accepted")

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=True)
    def test_partial_structured_metadata_never_falls_back(self):
        for corruption in ("fingerprint", "primary_severity"):
            with self.subTest(corruption=corruption):
                driver, vehicle = make_driver_vehicle()
                report = make_report(driver, vehicle)
                if corruption == "fingerprint":
                    report.submission_fingerprint = None
                    report.save(update_fields=["submission_fingerprint"])
                else:
                    report.diagnostic_snapshot["primary_decision"][
                        "severity_level"
                    ] = "low"
                    report.save(update_fields=["diagnostic_snapshot"])
                response = self._post(driver, report)
                self.assertEqual(response.status_code, 409, response.data)
                self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_dangerous_specialists_do_not_create_assistance(self):
        for kind, fuel in (
            ("fire", "petrol"),
            ("leak", "diesel"),
            ("electrical", "electric"),
        ):
            with self.subTest(kind=kind):
                driver, vehicle = make_driver_vehicle(fuel)
                report = make_report(driver, vehicle, kind)
                make_capability(
                    report,
                    fuels=["petrol", "diesel", "hybrid", "electric"],
                    services=["assessment", "recovery"],
                    emergency=True,
                )
                response = self._post(driver, report, assistance_type="recovery")
                self.assertEqual(response.status_code, 409, response.data)
                self.assertEqual(ServiceRequest.objects.count(), 0)
                self.assertEqual(ProviderMatch.objects.count(), 0)
                self.assertEqual(RequestStatusHistory.objects.count(), 0)
                report.refresh_from_db()
                self.assertFalse(report.assistance_requested)

    @override_settings(ROADASSIST_LEGACY_DIAGNOSTICS_ENABLED=True)
    def test_legacy_explicit_recovery_is_not_silently_dropped(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        response = self._post(driver, report, assistance_type="recovery")
        self.assertEqual(response.status_code, 409, response.data)
        self.assertIn("assistance_type", response.data)
        self.assertEqual(ServiceRequest.objects.count(), 0)


class AssistanceEligibilityTests(APITestCase):
    def setUp(self):
        self.eligibility_url = reverse("service_requests:driver-assistance-eligibility")
        self.create_url = reverse("service_requests:driver-request-list-create")

    def _database_state(self):
        """
        Compare complete persisted rows, not just counts.

        Fixture creation happens before taking these snapshots.
        Only the isolated Django test database is inspected.
        """
        return {
            "requests": list(ServiceRequest.objects.order_by("pk").values()),
            "reports": list(IssueReport.objects.order_by("pk").values()),
            "matches": list(ProviderMatch.objects.order_by("pk").values()),
            "histories": list(RequestStatusHistory.objects.order_by("pk").values()),
        }

    def _assert_eligibility(self, driver, *, eligible, reason):
        self.client.force_authenticate(user=driver)
        before = self._database_state()
        response = self.client.get(self.eligibility_url)
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(response.data, {"eligible": eligible, "reason": reason})
        self.assertIs(response.data["eligible"], eligible)
        self.assertEqual(response.get("Cache-Control"), "no-store")
        self.assertEqual(self._database_state(), before)

    def test_driver_without_blocking_requests_is_eligible(self):
        driver, _ = make_driver_vehicle()
        self.assertEqual(self.eligibility_url, "/api/service-requests/eligibility/")
        self._assert_eligibility(driver, eligible=True, reason="eligible")

    def test_each_active_status_blocks_eligibility(self):
        active_statuses = (
            ServiceRequest.Status.REQUESTED,
            ServiceRequest.Status.MATCHED,
            ServiceRequest.Status.ACCEPTED,
            ServiceRequest.Status.ON_THE_WAY,
            ServiceRequest.Status.ARRIVED,
            ServiceRequest.Status.IN_PROGRESS,
            ServiceRequest.Status.AWAITING_DRIVER_CONFIRMATION,
        )
        for request_status in active_statuses:
            with self.subTest(status=request_status):
                driver, vehicle = make_driver_vehicle()
                report = make_legacy_report(driver, vehicle)
                stored_request(report, legacy=True, status=request_status)
                self._assert_eligibility(
                    driver, eligible=False, reason="active_request"
                )

    def test_completed_request_requires_payment(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        stored_request(report, legacy=True, status=ServiceRequest.Status.COMPLETED)
        self._assert_eligibility(driver, eligible=False, reason="payment_required")

    def test_completed_request_precedes_a_newer_active_request(self):
        driver, vehicle = make_driver_vehicle()
        completed_report = make_legacy_report(driver, vehicle)
        completed = stored_request(
            completed_report, legacy=True, status=ServiceRequest.Status.COMPLETED
        )
        active_report = make_legacy_report(driver, vehicle)
        active = stored_request(
            active_report, legacy=True, status=ServiceRequest.Status.REQUESTED
        )
        ServiceRequest.objects.filter(pk=active.pk).update(
            requested_at=completed.requested_at + timedelta(minutes=1)
        )
        active.refresh_from_db()
        self.assertGreater(active.requested_at, completed.requested_at)
        self._assert_eligibility(driver, eligible=False, reason="payment_required")

    def test_supported_nonblocking_statuses_allow_eligibility(self):
        nonblocking_statuses = (
            ServiceRequest.Status.DRAFT,
            ServiceRequest.Status.REJECTED,
            ServiceRequest.Status.CANCELLED,
        )
        for request_status in nonblocking_statuses:
            with self.subTest(status=request_status):
                driver, vehicle = make_driver_vehicle()
                report = make_legacy_report(driver, vehicle)
                stored_request(report, legacy=True, status=request_status)
                self._assert_eligibility(driver, eligible=True, reason="eligible")

    def test_another_drivers_blockers_do_not_affect_eligibility(self):
        driver, _ = make_driver_vehicle()
        other_driver, other_vehicle = make_driver_vehicle()
        for request_status in (
            ServiceRequest.Status.REQUESTED,
            ServiceRequest.Status.COMPLETED,
        ):
            report = make_legacy_report(other_driver, other_vehicle)
            stored_request(report, legacy=True, status=request_status)
        self._assert_eligibility(driver, eligible=True, reason="eligible")
        self._assert_eligibility(
            other_driver, eligible=False, reason="payment_required"
        )

    def test_unauthenticated_and_non_driver_users_are_denied(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        stored_request(report, legacy=True)
        self.client.force_authenticate(user=None)
        before = self._database_state()
        response = self.client.get(self.eligibility_url)
        self.assertEqual(response.status_code, 401, response.data)
        self.assertEqual(self._database_state(), before)
        for role in ("provider", "admin"):
            with self.subTest(role=role):
                self.client.force_authenticate(user=make_user(role))
                before = self._database_state()
                response = self.client.get(self.eligibility_url)
                self.assertEqual(response.status_code, 403, response.data)
                self.assertEqual(self._database_state(), before)

    def test_get_preserves_existing_reports_requests_matches_and_history(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        _, capability = make_capability(report, fuels=[], services=[])
        request, match = pending_offer(report, capability, legacy=True)
        self.assertTrue(ServiceRequest.objects.filter(pk=request.pk).exists())
        self.assertTrue(IssueReport.objects.filter(pk=report.pk).exists())
        self.assertTrue(ProviderMatch.objects.filter(pk=match.pk).exists())
        self.assertTrue(
            RequestStatusHistory.objects.filter(service_request=request).exists()
        )
        self._assert_eligibility(driver, eligible=False, reason="active_request")

    def test_mutating_methods_are_rejected_without_database_changes(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        self.client.force_authenticate(user=driver)
        payload = {
            "issue_report_id": report.pk,
            "breakdown_address": "Fictional test location",
            "breakdown_latitude": "1.000000",
            "breakdown_longitude": "2.000000",
        }
        for method_name in ("post", "put", "patch", "delete"):
            with self.subTest(method=method_name):
                before = self._database_state()
                response = getattr(self.client, method_name)(
                    self.eligibility_url, payload, format="json"
                )
                self.assertEqual(response.status_code, 405, response.data)
                self.assertEqual(self._database_state(), before)

    def test_head_and_options_are_read_only(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        stored_request(report, legacy=True)
        self.client.force_authenticate(user=driver)
        for method_name in ("head", "options"):
            with self.subTest(method=method_name):
                before = self._database_state()
                response = getattr(self.client, method_name)(self.eligibility_url)
                self.assertEqual(response.status_code, 200)
                self.assertEqual(self._database_state(), before)
                if method_name == "head":
                    self.assertEqual(response.content, b"")
                    self.assertEqual(response.get("Cache-Control"), "no-store")

    def test_successful_check_cannot_bypass_final_creation_restrictions(self):
        activate_references()
        cases = (
            (ServiceRequest.Status.REQUESTED, "active"),
            (ServiceRequest.Status.COMPLETED, "payment"),
        )
        for blocking_status, expected_message in cases:
            with self.subTest(status=blocking_status):
                driver, vehicle = make_driver_vehicle()
                target_report = make_report(driver, vehicle)
                self._assert_eligibility(driver, eligible=True, reason="eligible")
                blocking_report = make_report(driver, vehicle)
                stored_request(blocking_report, status=blocking_status)
                before = self._database_state()
                response = self.client.post(
                    self.create_url,
                    {
                        "issue_report_id": target_report.pk,
                        "breakdown_address": "Fictional test location",
                        "breakdown_latitude": "1.000000",
                        "breakdown_longitude": "2.000000",
                        "assistance_type": "assessment",
                        "urgency_level": "medium",
                    },
                    format="json",
                )
                self.assertEqual(response.status_code, 400, response.data)
                self.assertIn(
                    expected_message,
                    str(response.data.get("detail", "")).lower(),
                )
                self.assertEqual(self._database_state(), before)
                target_report.refresh_from_db()
                self.assertFalse(target_report.assistance_requested)
                self.assertFalse(
                    ServiceRequest.objects.filter(issue_report=target_report).exists()
                )


class ProviderWorkflowChargeTests(APITestCase):
    def setUp(self):
        activate_references()

    def _offer(self, capability=None):
        driver, vehicle = make_driver_vehicle()
        report = make_report(driver, vehicle)
        if capability is None:
            provider, capability = make_capability(report)
        else:
            provider = capability.provider_profile

        request, match = pending_offer(report, capability)
        return driver, provider, capability, request, match

    def _accept(self, provider, match):
        self.client.force_authenticate(user=provider.user)
        return self.client.post(
            reverse(
                "service_requests:provider-match-accept",
                kwargs={"match_id": match.pk},
            ),
            {},
            format="json",
        )

    def _assign_mechanic(self, provider, request):
        """Supply the new dispatch precondition in legacy workflow tests."""
        self.client.force_authenticate(user=provider.user)
        response = self.client.patch(
            reverse(
                "service_requests:provider-assigned-mechanic",
                kwargs={"pk": request.pk},
            ),
            {
                "name": "Fictional Assigned Mechanic",
                "phone": "0771234567",
                "live_location_url": "https://maps.app.goo.gl/TestShare45678",
                "consent_confirmed": True,
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200, response.data)
        return response

    def _status(self, user, request, status, **extra):
        self.client.force_authenticate(user=user)
        return self.client.patch(
            reverse(
                "service_requests:provider-assigned-status",
                kwargs={"pk": request.pk},
            ),
            {"status": status, **extra},
            format="json",
        )

    def _confirm(self, user, request, **payload):
        self.client.force_authenticate(user=user)
        return self.client.post(
            reverse(
                "service_requests:driver-confirm-completion",
                kwargs={"pk": request.pk},
            ),
            payload,
            format="json",
        )

    def _started(self):
        driver, provider, capability, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)
        self._assign_mechanic(provider, request)
        for status in ("on_the_way", "arrived", "in_progress"):
            response = self._status(provider.user, request, status)
            self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        return driver, provider, request

    def _finish(self, provider, request, charge="1250.00"):
        return self._status(
            provider.user,
            request,
            "awaiting_driver_confirmation",
            final_service_charge=charge,
            work_summary="Battery connections secured and system checked.",
        )

    def _rows(self, response):
        return (
            response.data["results"]
            if isinstance(response.data, dict)
            else response.data
        )

    def test_one_garage_accepts_multiple_independent_jobs(self):
        driver_a, provider, capability, request_a, match_a = self._offer()
        driver_b, _, _, request_b, match_b = self._offer(capability)

        self.assertEqual(self._accept(provider, match_a).status_code, 200)
        self.assertEqual(self._accept(provider, match_b).status_code, 200)
        self._assign_mechanic(provider, request_a)

        response = self._status(
            provider.user,
            request_a,
            "on_the_way",
            provider_notes="Mechanic dispatched for the first job.",
        )
        self.assertEqual(response.status_code, 200, response.data)

        request_a.refresh_from_db()
        request_b.refresh_from_db()
        provider.refresh_from_db()

        self.assertEqual(request_a.status, "on_the_way")
        self.assertEqual(request_b.status, "accepted")
        self.assertEqual(request_b.provider_notes, "")
        self.assertTrue(provider.is_available)
        self.assertEqual(request_a.accepted_provider_id, provider.pk)
        self.assertEqual(request_b.accepted_provider_id, provider.pk)
        self.assertNotEqual(driver_a.pk, driver_b.pk)
        self.assertFalse(request_b.status_history.filter(status="on_the_way").exists())

        self.client.force_authenticate(user=provider.user)
        response = self.client.get(reverse("service_requests:provider-assigned-list"))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            {row["id"] for row in self._rows(response)},
            {request_a.pk, request_b.pk},
        )

    def test_contact_privacy_and_place_details_before_and_after_acceptance(self):
        driver, provider, _, request, match = self._offer()
        driver.first_name = "Fictional"
        driver.last_name = "Driver"
        driver.phone_number = "0770000001"
        driver.save(update_fields=["first_name", "last_name", "phone_number"])
        request.breakdown_place_label = "Fictional selected place"
        request.breakdown_address = "Near the blue gate"
        request.save(update_fields=["breakdown_place_label", "breakdown_address"])

        self.client.force_authenticate(user=provider.user)
        incoming = self.client.get(reverse("service_requests:provider-incoming"))
        self.assertEqual(incoming.status_code, 200)
        pending = self._rows(incoming)[0]["service_request"]
        self.assertNotIn("driver", pending)
        self.assertNotIn("phone_number", pending)
        for field in (
            "breakdown_place_label",
            "breakdown_address",
            "breakdown_latitude",
            "breakdown_longitude",
            "driver_notes",
        ):
            self.assertNotIn(field, pending)
        response = self._accept(provider, match)
        self.assertEqual(response.status_code, 200, response.data)
        assigned = response.data["service_request"]
        self.assertEqual(assigned["driver"]["display_name"], "Fictional Driver")
        self.assertEqual(assigned["driver"]["phone_number"], "0770000001")
        self.assertNotIn("email", assigned["driver"])
        self.assertEqual(assigned["breakdown_address"], "Near the blue gate")
        self.assertEqual(assigned["breakdown_place_label"], "Fictional selected place")
        self.assertEqual(Decimal(assigned["breakdown_latitude"]), Decimal("1.000000"))

        self.client.force_authenticate(user=driver)
        detail = self.client.get(
            reverse(
                "service_requests:driver-request-detail",
                kwargs={"pk": request.pk},
            )
        )
        business = detail.data["accepted_provider"]
        self.assertEqual(business["business_name"], provider.business_name)
        self.assertEqual(business["contact_number"], provider.contact_number)
        self.assertEqual(business["address"], provider.address)
        self.assertEqual(business["provider_type"], provider.provider_type)
        self.assertNotIn("email", business)
        self.assertNotIn("user", business)

    def test_foreign_provider_and_driver_cannot_access_assigned_job(self):
        driver, provider, _, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)
        foreign_provider = make_user("provider")
        foreign_driver = make_user("driver")

        self.client.force_authenticate(user=foreign_provider)
        response = self.client.get(
            reverse(
                "service_requests:provider-assigned-detail",
                kwargs={"pk": request.pk},
            )
        )
        self.assertEqual(response.status_code, 404)
        response = self._status(foreign_provider, request, "on_the_way")
        self.assertEqual(response.status_code, 404)

        self.client.force_authenticate(user=foreign_driver)
        response = self.client.get(
            reverse(
                "service_requests:driver-request-detail",
                kwargs={"pk": request.pk},
            )
        )
        self.assertEqual(response.status_code, 404)
        self.assertEqual(self._confirm(foreign_driver, request).status_code, 404)

    def test_provider_endpoints_require_provider_role(self):
        driver, provider, _, request, match = self._offer()
        url = reverse("service_requests:provider-incoming")

        self.client.force_authenticate(user=None)
        self.assertEqual(self.client.get(url).status_code, 401)

        for role in ("driver", "admin"):
            with self.subTest(role=role):
                self.client.force_authenticate(user=make_user(role))
                self.assertEqual(self.client.get(url).status_code, 403)

    def test_finish_records_charge_summary_and_driver_review_atomically(self):
        driver, provider, request = self._started()
        snapshot = request.issue_report.diagnostic_snapshot
        before = request.status_history.count()

        response = self._finish(provider, request)
        self.assertEqual(response.status_code, 200, response.data)
        payload = response.data["service_request"]
        self.assertEqual(payload["final_service_charge"], "1250.00")
        self.assertEqual(payload["service_charge_currency"], "LKR")

        request.refresh_from_db()
        self.assertEqual(request.status, "awaiting_driver_confirmation")
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertTrue(request.work_summary)
        self.assertEqual(request.status_history.count(), before + 1)

        self.client.force_authenticate(user=driver)
        detail = self.client.get(
            reverse(
                "service_requests:driver-request-detail",
                kwargs={"pk": request.pk},
            )
        )
        self.assertEqual(detail.data["final_service_charge"], "1250.00")
        self.assertEqual(detail.data["work_summary"], request.work_summary)

        self.assertEqual(self._confirm(driver, request).status_code, 400)
        self.assertEqual(
            self._confirm(
                driver,
                request,
                reviewed_service_charge="1200.00",
                reviewed_service_charge_revision=1,
            ).status_code,
            409,
        )
        self.assertEqual(
            self._confirm(
                provider.user,
                request,
                reviewed_service_charge="1250.00",
                reviewed_service_charge_revision=1,
            ).status_code,
            403,
        )

        response = self._confirm(
            driver,
            request,
            reviewed_service_charge="1250.00",
            reviewed_service_charge_revision=1,
        )
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.status, "completed")
        self.assertIsNotNone(request.completed_at)
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))

        request.issue_report.refresh_from_db()
        self.assertEqual(request.issue_report.diagnostic_snapshot, snapshot)
        self.assertEqual(request.status_history.filter(status="completed").count(), 1)

        repeated = self._confirm(
            driver,
            request,
            reviewed_service_charge="1250.00",
            reviewed_service_charge_revision=1,
        )
        self.assertEqual(repeated.status_code, 400)
        self.assertEqual(request.status_history.filter(status="completed").count(), 1)

        eligibility = self.client.get(
            reverse("service_requests:driver-assistance-eligibility")
        )
        self.assertEqual(
            eligibility.data,
            {"eligible": False, "reason": "payment_required"},
        )

    def test_explicit_zero_charge_is_not_a_missing_charge(self):
        driver, provider, request = self._started()
        response = self._finish(provider, request, "0.00")
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("0.00"))
        self.assertEqual(
            self._confirm(
                driver,
                request,
                reviewed_service_charge="0.00",
                reviewed_service_charge_revision=1,
            ).status_code,
            200,
        )

    def test_invalid_finish_payloads_leave_status_charge_and_history_unchanged(self):
        _, provider, request = self._started()
        before = request.status_history.count()
        base = {
            "final_service_charge": "1250.00",
            "work_summary": "Completed inspection.",
        }
        cases = [
            {"work_summary": "Completed inspection."},
            {"final_service_charge": "1250.00"},
            {**base, "final_service_charge": "-0.01"},
            {**base, "final_service_charge": "1.001"},
            {**base, "final_service_charge": "NaN"},
            {**base, "final_service_charge": "Infinity"},
            {**base, "final_service_charge": "100000000.00"},
            {**base, "final_service_charge": 1250.0},
            {**base, "final_service_charge": None},
            {**base, "work_summary": "   "},
            {**base, "work_summary": "x" * 2001},
            {**base, "driver_id": request.driver_id},
            {**base, "completed_at": "2026-01-01"},
        ]

        for fields in cases:
            with self.subTest(fields=list(fields)):
                response = self._status(
                    provider.user,
                    request,
                    "awaiting_driver_confirmation",
                    **fields,
                )
                self.assertEqual(response.status_code, 400, response.data)
                request.refresh_from_db()
                self.assertEqual(request.status, "in_progress")
                self.assertIsNone(request.final_service_charge)
                self.assertEqual(request.work_summary, "")
                self.assertEqual(request.status_history.count(), before)

    def test_ordinary_status_and_confirmation_inputs_cannot_rewrite_charge(self):
        driver, provider, request = self._started()
        response = self._status(
            provider.user,
            request,
            "on_the_way",
            final_service_charge="10.00",
            work_summary="Not finished.",
        )
        self.assertEqual(response.status_code, 400)

        self.assertEqual(self._finish(provider, request).status_code, 200)
        before = request.status_history.count()

        response = self._finish(provider, request, "500.00")
        self.assertEqual(response.status_code, 400)

        response = self._confirm(
            driver,
            request,
            reviewed_service_charge="1250.00",
            reviewed_service_charge_revision=1,
            final_service_charge="500.00",
        )
        self.assertEqual(response.status_code, 400)

        request.refresh_from_db()
        self.assertEqual(request.status, "awaiting_driver_confirmation")
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertEqual(request.status_history.count(), before)

        self.assertEqual(
            self._confirm(
                driver,
                request,
                reviewed_service_charge="1250.00",
                reviewed_service_charge_revision=1,
            ).status_code,
            200,
        )
        self.assertEqual(self._finish(provider, request, "500.00").status_code, 400)
        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))

    def test_direct_service_validation_cannot_skip_finish_requirements(self):
        from .services import (
            ServiceWorkflowError,
            transition_provider_status,
        )

        _, provider, request = self._started()
        before = request.status_history.count()

        with self.assertRaises(ServiceWorkflowError):
            transition_provider_status(
                request.pk,
                provider.user,
                "awaiting_driver_confirmation",
                final_service_charge="1.001",
                work_summary="Completed inspection.",
            )

        request.refresh_from_db()
        self.assertEqual(request.status, "in_progress")
        self.assertIsNone(request.final_service_charge)
        self.assertEqual(request.status_history.count(), before)

    def test_invalid_progress_and_duplicate_progress_do_not_add_history(self):
        _, provider, _, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)
        before = request.status_history.count()

        for status in ("arrived", "in_progress", "completed"):
            response = self._status(provider.user, request, status)
            self.assertEqual(response.status_code, 400)

        self.assertEqual(request.status_history.count(), before)
        self._assign_mechanic(provider, request)
        self.assertEqual(
            self._status(provider.user, request, "on_the_way").status_code,
            200,
        )
        self.assertEqual(
            self._status(provider.user, request, "on_the_way").status_code,
            400,
        )
        self.assertEqual(request.status_history.count(), before + 1)

    def test_historical_awaiting_request_without_charge_remains_compatible(self):
        driver, provider, _, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)

        # Simulate a record that was already waiting before this migration.
        ServiceRequest.objects.filter(pk=request.pk).update(
            status="awaiting_driver_confirmation"
        )

        response = self._confirm(driver, request)
        self.assertEqual(response.status_code, 200, response.data)
        self.assertIsNone(response.data["service_request"]["final_service_charge"])
        self.assertIsNone(response.data["service_request"]["service_charge_currency"])

    def test_failed_history_write_rolls_back_finish_and_returns_safe_503(self):
        _, provider, request = self._started()
        before = request.status_history.count()

        with patch(
            "service_requests.services.record_status_change",
            side_effect=OperationalError("private database details"),
        ):
            response = self._finish(provider, request)

        self.assertEqual(response.status_code, 503)
        self.assertEqual(response.data["code"], "workflow_confirmation_unavailable")
        self.assertNotIn("private database", str(response.data))
        request.refresh_from_db()
        self.assertEqual(request.status, "in_progress")
        self.assertIsNone(request.final_service_charge)
        self.assertEqual(request.work_summary, "")
        self.assertEqual(request.status_history.count(), before)

    def test_failed_compare_and_set_does_not_publish_finish_or_history(self):
        _, provider, request = self._started()
        before = request.status_history.count()

        with patch("service_requests.services.ServiceRequest.objects.filter") as query:
            query.return_value.update.return_value = 0
            response = self._finish(provider, request)

        self.assertEqual(response.status_code, 409)
        request.refresh_from_db()
        self.assertEqual(request.status, "in_progress")
        self.assertIsNone(request.final_service_charge)
        self.assertEqual(request.status_history.count(), before)

    def test_acceptance_and_cancellation_preserve_the_confirmed_winner(self):
        for cancel_first in (True, False):
            with self.subTest(cancel_first=cancel_first):
                driver, provider, _, request, match = self._offer()
                cancel_url = reverse(
                    "service_requests:driver-request-cancel",
                    kwargs={"pk": request.pk},
                )

                if cancel_first:
                    self.client.force_authenticate(user=driver)
                    self.assertEqual(self.client.post(cancel_url).status_code, 200)
                    self.assertEqual(self._accept(provider, match).status_code, 409)
                    expected = "cancelled"
                else:
                    self.assertEqual(self._accept(provider, match).status_code, 200)
                    self.client.force_authenticate(user=driver)
                    self.assertEqual(self.client.post(cancel_url).status_code, 400)
                    expected = "accepted"

                request.refresh_from_db()
                self.assertEqual(request.status, expected)
                self.assertFalse(
                    request.status_history.filter(
                        status=("accepted" if cancel_first else "cancelled")
                    ).exists()
                )

    def test_last_decline_returns_request_to_waiting_without_rematching(self):
        _, provider, _, request, match = self._offer()
        self.client.force_authenticate(user=provider.user)
        url = reverse(
            "service_requests:provider-match-reject",
            kwargs={"match_id": match.pk},
        )

        response = self.client.post(url)
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        match.refresh_from_db()
        self.assertEqual(request.status, "requested")
        self.assertEqual(match.response_status, "rejected")
        self.assertEqual(request.provider_matches.count(), 1)
        before = request.status_history.count()

        self.assertEqual(self.client.post(url).status_code, 409)
        self.assertEqual(request.status_history.count(), before)

    def test_model_database_and_admin_financial_safeguards(self):
        _, provider, request = self._started()
        self.assertEqual(self._finish(provider, request).status_code, 200)
        request.refresh_from_db()

        request.final_service_charge = Decimal("500.00")
        with self.assertRaises(ValidationError):
            request.full_clean()

        with self.assertRaises(IntegrityError):
            with transaction.atomic():
                ServiceRequest.objects.filter(pk=request.pk).update(
                    final_service_charge=Decimal("-1.00")
                )

        readonly = admin.site._registry[ServiceRequest].get_readonly_fields(
            None, request
        )
        for field in (
            "status",
            "accepted_provider",
            "completed_at",
            "final_service_charge",
            "work_summary",
        ):
            self.assertIn(field, readonly)

    def _finished_job(self):
        driver, provider, request = self._started()
        response = self._finish(provider, request)
        self.assertEqual(response.status_code, 200, response.data)
        request.refresh_from_db()
        self.assertEqual(request.service_charge_revision, 1)
        return driver, provider, request

    def _correct(
        self,
        user,
        request,
        *,
        amount="1500.00",
        revision=1,
        reason="Corrected the labour charge.",
    ):
        self.client.force_authenticate(user=user)
        return self.client.patch(
            reverse(
                "service_requests:provider-charge-correction",
                kwargs={"pk": request.pk},
            ),
            {
                "expected_charge_revision": revision,
                "final_service_charge": amount,
                "reason": reason,
            },
            format="json",
        )

    def test_correction_records_amounts_reason_actor_time_and_revision(self):
        driver, provider, request = self._finished_job()
        original_summary = request.work_summary
        before = request.status_history.count()

        response = self._correct(
            provider.user,
            request,
            reason="Corrected the labour entry.",
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(response.data["service_request"]["service_charge_revision"], 2)

        request.refresh_from_db()
        self.assertEqual(request.status, "awaiting_driver_confirmation")
        self.assertEqual(request.final_service_charge, Decimal("1500.00"))
        self.assertEqual(request.service_charge_revision, 2)
        self.assertEqual(request.work_summary, original_summary)
        self.assertEqual(request.status_history.count(), before + 1)

        audit = request.status_history.order_by("-pk").first()
        self.assertEqual(audit.changed_by_id, provider.user_id)
        self.assertIsNotNone(audit.created_at)
        self.assertEqual(audit.status, "awaiting_driver_confirmation")
        self.assertIn("LKR 1250.00 to LKR 1500.00", audit.note)
        self.assertIn("revision 2", audit.note)
        self.assertIn("Corrected the labour entry.", audit.note)

        self.client.force_authenticate(user=driver)
        response = self.client.get(
            reverse(
                "service_requests:driver-request-detail",
                kwargs={"pk": request.pk},
            )
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.data["final_service_charge"], "1500.00")
        self.assertEqual(response.data["service_charge_revision"], 2)
        self.assertEqual(response.data["work_summary"], original_summary)

    def test_duplicate_correction_and_noop_do_not_add_audit_entries(self):
        _, provider, request = self._finished_job()
        self.assertEqual(self._correct(provider.user, request).status_code, 200)
        before = request.status_history.count()

        duplicate = self._correct(provider.user, request)
        self.assertEqual(duplicate.status_code, 409)

        noop = self._correct(
            provider.user,
            request,
            amount="1500.00",
            revision=2,
        )
        self.assertEqual(noop.status_code, 400)

        request.refresh_from_db()
        self.assertEqual(request.service_charge_revision, 2)
        self.assertEqual(request.final_service_charge, Decimal("1500.00"))
        self.assertEqual(request.status_history.count(), before)

    def test_correction_requires_accepted_provider_and_waiting_status(self):
        driver, provider, _, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)

        before = request.status_history.count()
        response = self._correct(provider.user, request)
        self.assertEqual(response.status_code, 409)
        self.assertEqual(request.status_history.count(), before)

        driver, provider, request = self._finished_job()
        foreign_provider = make_user("provider")

        self.assertEqual(self._correct(foreign_provider, request).status_code, 404)
        self.assertEqual(self._correct(driver, request).status_code, 403)
        self.assertEqual(self._correct(make_user("admin"), request).status_code, 403)

        self.client.force_authenticate(user=None)
        response = self.client.patch(
            reverse(
                "service_requests:provider-charge-correction",
                kwargs={"pk": request.pk},
            ),
            {},
            format="json",
        )
        self.assertEqual(response.status_code, 401)

        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertEqual(request.service_charge_revision, 1)

    def test_invalid_correction_inputs_leave_charge_and_audit_unchanged(self):
        _, provider, request = self._finished_job()
        self.client.force_authenticate(user=provider.user)
        url = reverse(
            "service_requests:provider-charge-correction",
            kwargs={"pk": request.pk},
        )
        base = {
            "expected_charge_revision": 1,
            "final_service_charge": "1500.00",
            "reason": "Corrected labour entry.",
        }
        cases = [
            {key: value for key, value in base.items() if key != "reason"},
            {**base, "reason": "   "},
            {**base, "reason": "x" * 501},
            {**base, "reason": 123},
            {**base, "final_service_charge": "-1.00"},
            {**base, "final_service_charge": "1.001"},
            {**base, "final_service_charge": 1500.0},
            {**base, "expected_charge_revision": True},
            {**base, "expected_charge_revision": "1"},
            {**base, "work_summary": "Unapproved summary rewrite."},
            {**base, "accepted_provider": provider.pk},
        ]
        before = request.status_history.count()

        for payload in cases:
            with self.subTest(fields=list(payload)):
                response = self.client.patch(url, payload, format="json")
                self.assertEqual(response.status_code, 400, response.data)
                request.refresh_from_db()
                self.assertEqual(request.final_service_charge, Decimal("1250.00"))
                self.assertEqual(request.service_charge_revision, 1)
                self.assertEqual(request.status_history.count(), before)

    def test_driver_review_rejects_stale_revision_even_after_amount_round_trip(self):
        driver, provider, request = self._finished_job()

        self.assertEqual(
            self._correct(
                provider.user, request, amount="1500.00", revision=1
            ).status_code,
            200,
        )
        self.assertEqual(
            self._confirm(
                driver,
                request,
                reviewed_service_charge="1250.00",
                reviewed_service_charge_revision=1,
            ).status_code,
            409,
        )
        self.assertEqual(
            self._correct(
                provider.user,
                request,
                amount="1250.00",
                revision=2,
                reason="Removed an incorrectly included item.",
            ).status_code,
            200,
        )

        stale = self._confirm(
            driver,
            request,
            reviewed_service_charge="1250.00",
            reviewed_service_charge_revision=1,
        )
        self.assertEqual(stale.status_code, 409)

        confirmed = self._confirm(
            driver,
            request,
            reviewed_service_charge="1250.00",
            reviewed_service_charge_revision=3,
        )
        self.assertEqual(confirmed.status_code, 200, confirmed.data)

        request.refresh_from_db()
        before = request.status_history.count()
        self.assertEqual(request.status, "completed")

        correction = self._correct(
            provider.user,
            request,
            amount="1600.00",
            revision=3,
        )
        self.assertEqual(correction.status_code, 409)
        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertEqual(request.service_charge_revision, 3)
        self.assertEqual(request.status_history.count(), before)

    def test_amount_without_reviewed_revision_cannot_confirm_charged_job(self):
        driver, _, request = self._finished_job()
        self.client.force_authenticate(user=driver)
        response = self.client.post(
            reverse(
                "service_requests:driver-confirm-completion",
                kwargs={"pk": request.pk},
            ),
            {"reviewed_service_charge": "1250.00"},
            format="json",
        )
        self.assertEqual(response.status_code, 400)
        request.refresh_from_db()
        self.assertEqual(request.status, "awaiting_driver_confirmation")

    def test_historical_unrecorded_charge_cannot_be_backfilled_as_a_correction(self):
        driver, provider, _, request, match = self._offer()
        self.assertEqual(self._accept(provider, match).status_code, 200)
        ServiceRequest.objects.filter(pk=request.pk).update(
            status="awaiting_driver_confirmation"
        )

        response = self._correct(provider.user, request)
        self.assertEqual(response.status_code, 409)
        request.refresh_from_db()
        self.assertIsNone(request.final_service_charge)
        self.assertEqual(request.service_charge_revision, 0)

        self.assertEqual(self._confirm(driver, request).status_code, 200)

    def test_correction_audit_failure_rolls_back_amount_and_revision(self):
        _, provider, request = self._finished_job()
        before = request.status_history.count()

        with patch(
            "service_requests.services.record_status_change",
            side_effect=OperationalError("private database details"),
        ):
            response = self._correct(provider.user, request)

        self.assertEqual(response.status_code, 503)
        self.assertNotIn("private database", str(response.data))
        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertEqual(request.service_charge_revision, 1)
        self.assertEqual(request.status_history.count(), before)

    def test_correction_conditional_write_conflict_does_not_append_audit(self):
        _, provider, request = self._finished_job()
        before = request.status_history.count()

        with patch("service_requests.services.ServiceRequest.objects.filter") as query:
            query.return_value.update.return_value = 0
            response = self._correct(provider.user, request)
            self.assertEqual(query.call_args.kwargs["service_charge_revision"], 1)

        self.assertEqual(response.status_code, 409)
        request.refresh_from_db()
        self.assertEqual(request.final_service_charge, Decimal("1250.00"))
        self.assertEqual(request.service_charge_revision, 1)
        self.assertEqual(request.status_history.count(), before)

    def test_confirmation_conditional_write_checks_reviewed_revision(self):
        driver, _, request = self._finished_job()
        before = request.status_history.count()

        with patch("service_requests.services.ServiceRequest.objects.filter") as query:
            query.return_value.update.return_value = 0
            response = self._confirm(
                driver,
                request,
                reviewed_service_charge="1250.00",
                reviewed_service_charge_revision=1,
            )
            self.assertEqual(query.call_args.kwargs["service_charge_revision"], 1)

        self.assertEqual(response.status_code, 409)
        request.refresh_from_db()
        self.assertEqual(request.status, "awaiting_driver_confirmation")
        self.assertEqual(request.status_history.count(), before)

    def test_financial_audit_is_not_editable_or_deletable_through_admin(self):
        _, provider, request = self._finished_job()
        self.assertEqual(self._correct(provider.user, request).status_code, 200)
        request.refresh_from_db()
        audit = request.status_history.order_by("-pk").first()

        history_admin = admin.site._registry[RequestStatusHistory]
        request_admin = admin.site._registry[ServiceRequest]

        self.assertFalse(history_admin.has_add_permission(None))
        self.assertFalse(history_admin.has_change_permission(None, audit))
        self.assertFalse(history_admin.has_delete_permission(None, audit))
        self.assertFalse(request_admin.has_delete_permission(None, request))

        with self.assertRaises(PermissionDenied):
            history_admin.delete_queryset(
                None,
                RequestStatusHistory.objects.filter(pk=audit.pk),
            )
        with self.assertRaises(PermissionDenied):
            request_admin.delete_queryset(
                None,
                ServiceRequest.objects.filter(pk=request.pk),
            )

        self.assertTrue(RequestStatusHistory.objects.filter(pk=audit.pk).exists())
        self.assertTrue(ServiceRequest.objects.filter(pk=request.pk).exists())
