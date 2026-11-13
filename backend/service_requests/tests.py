from datetime import timedelta
from itertools import count
from uuid import UUID

from django.contrib.auth import get_user_model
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
        issue_category__code__in=codes,
        code__isnull=False,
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
        make="Fictional",
        model="Test vehicle",
        year=2022,
        vehicle_type="car",
        fuel_type=fuel,
        is_active=True,
    )
    return driver, vehicle


def make_report(driver, vehicle, kind="starting"):
    """
    Use the real accepted-snapshot path, not fabricated diagnostic JSON.
    Call outside additional transaction.atomic() blocks because the
    diagnostics service owns a durable transaction.
    """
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
        driver=driver,
        validated_data=serializer.validated_data,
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
        issue_category=(report.issue_category if category is None else category),
        fault_area=(report.possible_fault_area if fault is _DEFAULT_FAULT else fault),
        vehicle_type=(
            report.vehicle.vehicle_type if vehicle_type is None else vehicle_type
        ),
        supported_fuel_types=(
            [report.vehicle.fuel_type] if fuels is None else list(fuels)
        ),
        assistance_types=(["assessment"] if services is None else list(services)),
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
        update_fields=[
            "assistance_requested",
            "troubleshooting_status",
            "updated_at",
        ]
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
                "service_requests:provider-match-accept",
                kwargs={"match_id": match.pk},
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

                # Troubleshooting alone must not create assistance.
                self.assertEqual(ServiceRequest.objects.count(), before)

                overrides = {} if requested is None else {"urgency_level": requested}
                request = self._created(driver, report, **overrides)

                self.assertEqual(request.urgency_level, expected)
                self.assertEqual(request.assistance_type, "assessment")
                self.assertEqual(request.issue_category_id, report.issue_category_id)
                self.assertEqual(
                    request.possible_fault_area_id,
                    report.possible_fault_area_id,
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
                        is_resolved=True,
                        troubleshooting_status="resolved",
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
                    request.capability_scope,
                    "legacy_fuel_and_service_scope_unrecorded",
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
            "service_requests:provider-assigned-status",
            kwargs={"pk": request.pk},
        )
        for status in (
            "on_the_way",
            "arrived",
            "in_progress",
            "awaiting_driver_confirmation",
        ):
            response = self.client.patch(status_url, {"status": status}, format="json")
            self.assertEqual(response.status_code, 200, response.data)

        self.client.force_authenticate(user=driver)
        response = self.client.post(
            reverse(
                "service_requests:driver-confirm-completion",
                kwargs={"pk": request.pk},
            )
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
        self.assertEqual(
            response.data,
            {
                "eligible": eligible,
                "reason": reason,
            },
        )
        # Python considers 1 == True; require a real boolean as well.
        self.assertIs(response.data["eligible"], eligible)
        self.assertEqual(
            response.get("Cache-Control"),
            "no-store",
        )
        # Exact response equality above also rejects exposed request IDs
        # or any other unexpected response fields.
        self.assertEqual(self._database_state(), before)

    def test_driver_without_blocking_requests_is_eligible(self):
        driver, _ = make_driver_vehicle()

        self.assertEqual(
            self.eligibility_url,
            "/api/service-requests/eligibility/",
        )
        self._assert_eligibility(
            driver,
            eligible=True,
            reason="eligible",
        )

    def test_each_active_status_blocks_eligibility(self):
        # Explicit expected policy: do not derive test expectations from
        # the production ACTIVE_BLOCKING_STATUSES tuple.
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
                stored_request(
                    report,
                    legacy=True,
                    status=request_status,
                )

                self._assert_eligibility(
                    driver,
                    eligible=False,
                    reason="active_request",
                )

    def test_completed_request_requires_payment(self):
        driver, vehicle = make_driver_vehicle()
        report = make_legacy_report(driver, vehicle)
        stored_request(
            report,
            legacy=True,
            status=ServiceRequest.Status.COMPLETED,
        )

        self._assert_eligibility(
            driver,
            eligible=False,
            reason="payment_required",
        )

    def test_completed_request_precedes_a_newer_active_request(self):
        driver, vehicle = make_driver_vehicle()

        completed_report = make_legacy_report(driver, vehicle)
        completed = stored_request(
            completed_report,
            legacy=True,
            status=ServiceRequest.Status.COMPLETED,
        )

        active_report = make_legacy_report(driver, vehicle)
        active = stored_request(
            active_report,
            legacy=True,
            status=ServiceRequest.Status.REQUESTED,
        )

        # Ensure the active request is newer without relying on clock
        # resolution or insertion timing.
        ServiceRequest.objects.filter(pk=active.pk).update(
            requested_at=completed.requested_at + timedelta(minutes=1)
        )
        active.refresh_from_db()
        self.assertGreater(active.requested_at, completed.requested_at)

        self._assert_eligibility(
            driver,
            eligible=False,
            reason="payment_required",
        )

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
                stored_request(
                    report,
                    legacy=True,
                    status=request_status,
                )

                self._assert_eligibility(
                    driver,
                    eligible=True,
                    reason="eligible",
                )

    def test_another_drivers_blockers_do_not_affect_eligibility(self):
        driver, _ = make_driver_vehicle()
        other_driver, other_vehicle = make_driver_vehicle()

        for request_status in (
            ServiceRequest.Status.REQUESTED,
            ServiceRequest.Status.COMPLETED,
        ):
            report = make_legacy_report(other_driver, other_vehicle)
            stored_request(
                report,
                legacy=True,
                status=request_status,
            )

        self._assert_eligibility(
            driver,
            eligible=True,
            reason="eligible",
        )
        # Confirm the foreign records genuinely block their owner.
        self._assert_eligibility(
            other_driver,
            eligible=False,
            reason="payment_required",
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
        _, capability = make_capability(
            report,
            fuels=[],
            services=[],
        )
        request, match = pending_offer(
            report,
            capability,
            legacy=True,
        )

        # Ensure the no-mutation assertion exercises populated tables.
        self.assertTrue(ServiceRequest.objects.filter(pk=request.pk).exists())
        self.assertTrue(IssueReport.objects.filter(pk=report.pk).exists())
        self.assertTrue(ProviderMatch.objects.filter(pk=match.pk).exists())
        self.assertTrue(
            RequestStatusHistory.objects.filter(service_request=request).exists()
        )

        self._assert_eligibility(
            driver,
            eligible=False,
            reason="active_request",
        )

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
                    self.eligibility_url,
                    payload,
                    format="json",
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
                    self.assertEqual(
                        response.get("Cache-Control"),
                        "no-store",
                    )

    def test_successful_check_cannot_bypass_final_creation_restrictions(self):
        # Use the existing real structured-report fixture for final POSTs.
        # Activation affects only this isolated test database.
        activate_references()

        cases = (
            (ServiceRequest.Status.REQUESTED, "active"),
            (ServiceRequest.Status.COMPLETED, "payment"),
        )

        for blocking_status, expected_message in cases:
            with self.subTest(status=blocking_status):
                driver, vehicle = make_driver_vehicle()
                target_report = make_report(driver, vehicle)

                self._assert_eligibility(
                    driver,
                    eligible=True,
                    reason="eligible",
                )

                # Eligibility changes AFTER the successful GET.
                # Use a different report so rejection cannot merely be
                # the duplicate-IssueReport check.
                blocking_report = make_report(driver, vehicle)
                stored_request(
                    blocking_report,
                    status=blocking_status,
                )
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
