from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
from datetime import timedelta
from decimal import Decimal
from threading import Barrier
from unittest.mock import patch

from django.contrib import admin
from django.core.exceptions import PermissionDenied, ValidationError
from django.db import (
    IntegrityError,
    OperationalError,
    close_old_connections,
    transaction,
)
from django.test import TransactionTestCase
from django.urls import reverse
from django.utils import timezone
from rest_framework.test import APITestCase

from diagnostics.models import IssueReport
from diagnostics.skip import (
    SkipTroubleshootingRequestSerializer,
    submit_skipped_troubleshooting,
)
from matching.models import ProviderMatch
from matching.offer_policy import matching_state
from matching.services import (
    calculate_distance_km,
    generate_provider_matches,
    rank_provider_candidates,
)
from providers.models import ProviderCapability, ProviderProfile
from . import tests as fixtures
from .models import ServiceRequest
from .serializers import IssueReportSummarySerializer
from .services import (
    ServiceWorkflowError,
    accept_provider_match,
    cancel_driver_request,
    retry_provider_matching,
    save_assigned_mechanic,
    transition_provider_status,
)


class Phase6Tests(APITestCase):
    def setUp(self):
        fixtures.activate_references()
        self.now = timezone.now()
        self.clock = patch("django.utils.timezone.now", return_value=self.now)
        self.mock_clock = self.clock.start()
        self.addCleanup(self.clock.stop)

    def advance(self, seconds):
        self.now += timedelta(seconds=seconds)
        self.mock_clock.return_value = self.now

    def new_request(self, *, providers=1, kind="starting"):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle, kind)
        garages = [fixtures.make_capability(report)[0] for _ in range(providers)]
        self.client.force_authenticate(user=driver)
        response = self.client.post(
            reverse("service_requests:driver-request-list-create"),
            {
                "issue_report_id": report.pk,
                "breakdown_latitude": "1.000000",
                "breakdown_longitude": "2.000000",
                "breakdown_place_label": "Fictional selected place",
                "breakdown_address": "Fictional landmark",
                "assistance_type": "assessment",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 201, response.data)
        request = ServiceRequest.objects.get(pk=response.data["service_request"]["id"])
        return driver, report, request, garages

    def retry(self, driver, request, revision=None):
        request.refresh_from_db()
        self.client.force_authenticate(user=driver)
        return self.client.post(
            reverse(
                "service_requests:driver-retry-matching", kwargs={"pk": request.pk}
            ),
            {
                "expected_revision": (
                    request.matching_revision if revision is None else revision
                )
            },
            format="json",
        )

    def respond(self, provider, match, action):
        self.client.force_authenticate(user=provider.user)
        return self.client.post(
            reverse(
                f"service_requests:provider-match-{action}",
                kwargs={"match_id": match.pk},
            )
        )

    def incoming(self, provider):
        self.client.force_authenticate(user=provider.user)
        response = self.client.get(reverse("service_requests:provider-incoming"))
        self.assertEqual(response.status_code, 200)
        return (
            response.data
            if isinstance(response.data, list)
            else response.data["results"]
        )

    def test_reject_retry_reject_cancel_allows_a_new_request(self):
        driver, _, request, garages = self.new_request()
        provider = garages[0]
        first = request.provider_matches.get()

        self.assertEqual(self.respond(provider, first, "reject").status_code, 200)
        self.assertEqual(self.incoming(provider), [])
        request.refresh_from_db()
        retry_state = matching_state(request)
        self.assertEqual(retry_state["state"], "declined")
        self.assertTrue(retry_state["can_retry"])
        self.assertEqual(retry_state["retry_after_seconds"], 0)

        # A genuine decline permits immediate explicit retry on the same ID.
        self.assertEqual(self.retry(driver, request).status_code, 200)
        second = request.provider_matches.get(matching_round=2)
        self.assertNotEqual(first.pk, second.pk)
        self.assertEqual(
            [row["id"] for row in self.incoming(provider)], [second.pk]
        )

        self.assertEqual(self.respond(provider, second, "reject").status_code, 200)
        self.assertEqual(self.incoming(provider), [])

        self.client.force_authenticate(user=driver)
        cancelled = self.client.post(reverse(
            "service_requests:driver-request-cancel",
            kwargs={"pk": request.pk},
        ))
        self.assertEqual(cancelled.status_code, 200, cancelled.data)
        request.refresh_from_db()
        self.assertEqual(request.status, "cancelled")
        self.assertIsNotNone(request.cancelled_at)

        eligibility = self.client.get(reverse(
            "service_requests:driver-assistance-eligibility"
        ))
        self.assertEqual(eligibility.status_code, 200)
        self.assertEqual(
            eligibility.data, {"eligible": True, "reason": "eligible"}
        )

        fresh_report = fixtures.make_report(driver, request.vehicle)
        created = self.client.post(
            reverse("service_requests:driver-request-list-create"),
            {
                "issue_report_id": fresh_report.pk,
                "breakdown_latitude": "1.000000",
                "breakdown_longitude": "2.000000",
                "breakdown_address": "Fictional new incident",
                "assistance_type": "assessment",
            },
            format="json",
        )
        self.assertEqual(created.status_code, 201, created.data)
        self.assertNotEqual(created.data["service_request"]["id"], request.pk)
        self.assertEqual(ServiceRequest.objects.count(), 2)
        self.assertEqual(
            list(request.provider_matches.order_by("matching_round")
                 .values_list("response_status", flat=True)),
            ["rejected", "rejected"],
        )

    def test_provider_assessment_metadata_from_saved_snapshot(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        data = IssueReportSummarySerializer(report).data
        self.assertEqual(data["assessment_mode"], "structured")
        self.assertEqual(
            data["preliminary_assessment"],
            report.diagnostic_snapshot["primary_decision"]["outcome"],
        )
        self.assertEqual(data["recommended_action"], report.recommended_action)
        self.assertEqual(data["safety_warning"], report.safety_warning)

        # Mutable workflow status cannot rewrite saved evaluation provenance.
        report.troubleshooting_status = "skipped"
        self.assertEqual(
            IssueReportSummarySerializer(report).data["assessment_mode"],
            "structured",
        )

        skip = SkipTroubleshootingRequestSerializer(data={
            "submission_id": str(uuid4()),
            "vehicle_id": vehicle.pk,
            "category_code": "starting_battery",
            "description": "Fictional direct-assistance incident.",
        })
        skip.is_valid(raise_exception=True)
        skipped = submit_skipped_troubleshooting(
            driver=driver, validated_data=skip.validated_data,
        ).report
        skipped_data = IssueReportSummarySerializer(skipped).data
        self.assertEqual(skipped_data["assessment_mode"], "skipped")
        self.assertIsNone(skipped_data["preliminary_assessment"])
        self.assertEqual(skipped_data["safety_warning"], skipped.safety_warning)

        legacy = fixtures.make_legacy_report(driver, vehicle)
        legacy_data = IssueReportSummarySerializer(legacy).data
        self.assertEqual(legacy_data["assessment_mode"], "unrecorded")
        self.assertIsNone(legacy_data["preliminary_assessment"])

    def test_initial_no_match_allows_immediate_explicit_retries(self):
        driver, _, request, _ = self.new_request(providers=0)
        self.assertEqual(request.matching_revision, 1)
        self.assertEqual(request.last_matching_attempt_at, self.now)

        state = matching_state(request)
        self.assertEqual(state["state"], "no_match")
        self.assertTrue(state["can_retry"])
        self.assertEqual(state["reason"], "ready")
        self.assertEqual(state["retry_after_seconds"], 0)

        first_retry = self.retry(driver, request)
        self.assertEqual(first_retry.status_code, 200, first_retry.data)
        self.assertEqual(first_retry.data["match_count"], 0)
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 2)

        # If the search still finds no Provider, the Driver can deliberately
        # submit again; no ServiceRequest or fake ProviderMatch is created.
        next_state = matching_state(request)
        self.assertEqual(next_state["state"], "no_match")
        self.assertTrue(next_state["can_retry"])
        self.assertEqual(next_state["retry_after_seconds"], 0)

        second_retry = self.retry(driver, request)
        self.assertEqual(second_retry.status_code, 200, second_retry.data)
        self.assertEqual(second_retry.data["match_count"], 0)
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 3)
        self.assertEqual(request.provider_matches.count(), 0)
        self.assertEqual(ServiceRequest.objects.count(), 1)

    def test_unavailable_pending_offer_keeps_retry_cooldown(self):
        driver, _, request, garages = self.new_request()
        ProviderProfile.objects.filter(pk=garages[0].pk).update(
            is_available=False
        )
        request.refresh_from_db()

        state = matching_state(request)
        self.assertEqual(state["state"], "unavailable")
        self.assertFalse(state["can_retry"])
        self.assertEqual(state["reason"], "cooldown")
        self.assertEqual(state["retry_after_seconds"], 60)
        self.assertEqual(self.retry(driver, request).status_code, 409)

    def test_declined_without_eligible_provider_allows_one_immediate_recheck(self):
        driver, _, request, garages = self.new_request()
        provider = garages[0]
        first = request.provider_matches.get()
        self.assertEqual(self.respond(provider, first, "reject").status_code, 200)

        # A Provider may become unavailable after declining. The Driver can
        # immediately request one new search without a fabricated offer.
        ProviderProfile.objects.filter(pk=provider.pk).update(is_available=False)
        request.refresh_from_db()
        state = matching_state(request)
        self.assertEqual(state["state"], "declined")
        self.assertEqual(state["eligible_provider_count"], 0)
        self.assertTrue(state["can_retry"])
        self.assertEqual(state["reason"], "ready")
        self.assertEqual(state["retry_after_seconds"], 0)

        retry = self.retry(driver, request)
        self.assertEqual(retry.status_code, 200, retry.data)
        self.assertEqual(retry.data["match_count"], 0)
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 2)
        self.assertEqual(
            list(request.provider_matches.values_list("pk", flat=True)),
            [first.pk],
        )
        self.assertEqual(ServiceRequest.objects.count(), 1)

        # If that recheck still finds no Provider, the request remains
        # immediately retryable. Each explicit action creates a new round,
        # not a duplicate ServiceRequest or a fabricated offer.
        after = matching_state(request)
        self.assertEqual(after["state"], "no_match")
        self.assertTrue(after["can_retry"])
        self.assertEqual(after["reason"], "ready")
        self.assertEqual(after["retry_after_seconds"], 0)

        second_retry = self.retry(driver, request)
        self.assertEqual(second_retry.status_code, 200, second_retry.data)
        self.assertEqual(second_retry.data["match_count"], 0)
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 3)
        self.assertEqual(ServiceRequest.objects.count(), 1)

    def test_first_rejection_reoffers_and_second_rejection_reaches_cap(self):
        driver, _, request, garages = self.new_request()
        provider = garages[0]
        first = request.provider_matches.get()
        self.assertEqual(first.offer_number, 1)
        self.assertEqual(first.expires_at, self.now + timedelta(minutes=5))
        self.assertEqual(self.respond(provider, first, "reject").status_code, 200)
        first.refresh_from_db()
        rejected_at = first.responded_at

        request.refresh_from_db()
        state = matching_state(request)
        self.assertTrue(state["can_retry"])
        self.assertEqual(state["retry_after_seconds"], 0)
        before = (ServiceRequest.objects.count(), IssueReport.objects.count())
        response = self.retry(driver, request)
        self.assertEqual(response.status_code, 200, response.data)
        second = request.provider_matches.get(matching_round=2)
        self.assertEqual(second.offer_number, 2)
        self.assertEqual(second.provider_profile_id, provider.pk)
        first.refresh_from_db()
        self.assertEqual(first.response_status, "rejected")
        self.assertEqual(first.responded_at, rejected_at)
        self.assertEqual(
            (ServiceRequest.objects.count(), IssueReport.objects.count()), before
        )
        request.refresh_from_db()
        self.assertEqual(request.breakdown_latitude, Decimal("1.000000"))
        self.assertEqual(request.breakdown_longitude, Decimal("2.000000"))
        self.assertEqual(request.breakdown_place_label, "Fictional selected place")

        self.assertEqual(self.respond(provider, second, "reject").status_code, 200)
        self.advance(60)
        request.refresh_from_db()
        self.assertEqual(matching_state(request)["reason"], "offer_limit")
        self.assertEqual(self.retry(driver, request).status_code, 409)
        self.assertEqual(request.provider_matches.count(), 2)

        # A newly eligible Provider unblocks a later round, without reoffering
        # either of the first Provider's exhausted offer slots.
        new_provider, _ = fixtures.make_capability(request.issue_report)
        response = self.retry(driver, request)
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(response.data["match_count"], 1)
        self.assertEqual(
            list(
                request.provider_matches.filter(matching_round=3).values_list(
                    "provider_profile_id", flat=True
                )
            ),
            [new_provider.pk],
        )

    def test_provider_can_accept_second_offer_but_not_old_offer(self):
        driver, _, request, garages = self.new_request()
        provider = garages[0]
        first = request.provider_matches.get()
        self.assertEqual(self.respond(provider, first, "reject").status_code, 200)
        self.advance(60)
        self.assertEqual(self.retry(driver, request).status_code, 200)
        second = request.provider_matches.get(matching_round=2)
        self.assertEqual(self.respond(provider, first, "accept").status_code, 409)
        self.assertEqual(self.respond(provider, second, "accept").status_code, 200)
        request.refresh_from_db()
        self.assertEqual(request.accepted_provider_id, provider.pk)
        self.assertEqual(self.retry(driver, request).status_code, 409)
        first.refresh_from_db()
        self.assertEqual(first.response_status, "rejected")
        self.assertEqual(request.provider_matches.count(), 2)

    def test_expired_closed_and_rejected_rows_all_consume_budget(self):
        for status in ("expired", "closed", "rejected"):
            with self.subTest(status=status):
                driver, _, request, garages = self.new_request()
                provider = garages[0]
                first = request.provider_matches.get()
                ProviderMatch.objects.filter(pk=first.pk).update(
                    response_status=status, responded_at=self.now
                )
                self.advance(60)
                self.assertEqual(self.retry(driver, request).status_code, 200)
                second = request.provider_matches.get(matching_round=2)
                ProviderMatch.objects.filter(pk=second.pk).update(
                    response_status=status, responded_at=self.now
                )
                self.advance(60)
                request.refresh_from_db()
                self.assertFalse(matching_state(request)["can_retry"])
                self.assertEqual(self.retry(driver, request).status_code, 409)
                self.assertEqual(
                    request.provider_matches.filter(
                        provider_profile=provider
                    ).count(),
                    2,
                )

                # Isolate the next subtest from this Provider.
                ProviderProfile.objects.filter(
                    pk=provider.pk
                ).update(is_available=False)

    def test_expiry_old_round_and_waiting_guards(self):
        driver, _, request, garages = self.new_request()
        old = request.provider_matches.get()
        self.assertEqual(matching_state(request)["state"], "waiting")
        self.assertEqual(self.retry(driver, request).status_code, 409)
        self.advance(300)
        self.assertEqual(matching_state(request)["state"], "expired")
        self.assertEqual(self.respond(garages[0], old, "accept").status_code, 409)
        self.assertEqual(self.retry(driver, request).status_code, 200)
        old.refresh_from_db()
        self.assertEqual(old.response_status, "expired")
        # Prove round fencing independently of status/expiry fencing.
        ProviderMatch.objects.filter(pk=old.pk).update(
            response_status="pending",
            responded_at=None,
            expires_at=self.now + timedelta(minutes=5),
        )
        self.assertEqual(self.respond(garages[0], old, "accept").status_code, 409)

    def test_constraints_prevent_same_round_duplicates_and_third_offer(self):
        _, _, request, _ = self.new_request()
        original = request.provider_matches.get()
        common = dict(
            service_request=request,
            provider_profile=original.provider_profile,
            matched_capability=original.matched_capability,
            distance_km="0.00",
            match_score="95.00",
            match_reason="Fixture",
        )
        for round_number, offer_number in ((1, 2), (2, 1), (3, 3)):
            with self.subTest(round=round_number, number=offer_number):
                with self.assertRaises(IntegrityError), transaction.atomic():
                    ProviderMatch.objects.create(
                        **common,
                        rank=99,
                        matching_round=round_number,
                        offer_number=offer_number,
                    )
        self.assertEqual(request.provider_matches.count(), 1)

    def test_ineligible_provider_not_visible_or_reoffered_and_g1_reactivation(self):
        for change in (
            "approval",
            "availability",
            "radius",
            "capability",
            "fuel",
            "make",
            "category",
            "fault",
        ):
            with self.subTest(change=change):
                fixtures.activate_references()
                driver, _, request, garages = self.new_request()
                provider = garages[0]
                offer = request.provider_matches.get(provider_profile=provider)
                capability = offer.matched_capability
                if change in ("approval", "availability", "radius"):
                    ProviderProfile.objects.filter(pk=provider.pk).update(
                        **{
                            "approval": {"is_verified": False},
                            "availability": {"is_available": False},
                            "radius": {"latitude": "1.500000"},
                        }[change]
                    )
                elif change in ("capability", "fuel", "make"):
                    ProviderCapability.objects.filter(pk=capability.pk).update(
                        **{
                            "capability": {"is_active": False},
                            "fuel": {"supported_fuel_types": ["diesel"]},
                            "make": {"supported_makes": ["suzuki"]},
                        }[change]
                    )
                elif change == "category":
                    request.issue_category.__class__.objects.filter(
                        pk=request.issue_category_id
                    ).update(is_active=False)
                else:
                    request.possible_fault_area.__class__.objects.filter(
                        pk=request.possible_fault_area_id
                    ).update(is_active=False)
                self.assertEqual(self.incoming(provider), [])
                self.assertIn(
                    self.respond(provider, offer, "accept").status_code, (400, 409)
                )
                request.refresh_from_db()
                self.assertNotIn(
                    provider.pk,
                    [
                        item["provider_profile"].pk
                        for item in rank_provider_candidates(request)
                    ],
                )
                if change in ("category", "fault"):
                    fixtures.activate_references()
                    request.refresh_from_db()
                    self.assertEqual(len(self.incoming(provider)), 1)
                    self.assertEqual(
                        self.respond(provider, offer, "accept").status_code, 200
                    )
                    # Deactivating references must not break an accepted job.
                    request.issue_category.__class__.objects.filter(
                        pk=request.issue_category_id
                    ).update(is_active=False)
                    save_assigned_mechanic(
                        request.pk,
                        provider.user,
                        name="Fictional Assigned Mechanic",
                        phone="0771234567",
                        live_location_url="https://maps.app.goo.gl/TestShare45678",
                    )
                    transition_provider_status(request.pk, provider.user, "on_the_way")
                    fixtures.activate_references()

    def test_privacy_and_authorization(self):
        driver, _, request, garages = self.new_request()
        provider = garages[0]
        incoming = self.incoming(provider)[0]["service_request"]
        for field in (
            "driver",
            "breakdown_latitude",
            "breakdown_longitude",
            "breakdown_place_label",
            "breakdown_address",
            "driver_notes",
        ):
            self.assertNotIn(field, incoming)
        other, _ = fixtures.make_capability(request.issue_report)
        self.assertEqual(self.incoming(other), [])

        url = reverse(
            "service_requests:driver-retry-matching", kwargs={"pk": request.pk}
        )
        self.client.force_authenticate(user=None)
        self.assertIn(
            self.client.post(url, {"expected_revision": 1}, format="json").status_code,
            (401, 403),
        )
        for role, expected in (("driver", 404), ("provider", 403), ("admin", 403)):
            self.client.force_authenticate(user=fixtures.make_user(role))
            self.assertEqual(
                self.client.post(
                    url, {"expected_revision": 1}, format="json"
                ).status_code,
                expected,
            )
        self.client.force_authenticate(user=driver)
        for payload in (
            {},
            {"expected_revision": True},
            {"expected_revision": 1, "driver": driver.pk},
        ):
            self.assertEqual(
                self.client.post(url, payload, format="json").status_code, 400
            )

    def test_terminal_invalid_context_payment_and_rollback_guards(self):
        for status in ("cancelled", "completed", "accepted"):
            driver, _, request, _ = self.new_request(providers=0)
            ServiceRequest.objects.filter(pk=request.pk).update(status=status)
            self.assertEqual(self.retry(driver, request).status_code, 409)

        driver, _, request, _ = self.new_request(providers=0)
        self.advance(60)
        request.vehicle.is_active = False
        request.vehicle.save(update_fields=["is_active"])
        self.assertEqual(self.retry(driver, request).status_code, 409)

        driver, _, request, _ = self.new_request(providers=0, kind="emergency")
        self.advance(60)
        self.assertEqual(self.retry(driver, request).status_code, 409)

        driver, _, request, _ = self.new_request(providers=0)
        self.advance(60)
        legacy = fixtures.make_legacy_report(driver, request.vehicle)
        fixtures.stored_request(legacy, legacy=True, status="completed")
        self.assertEqual(self.retry(driver, request).status_code, 409)

        driver, _, request, _ = self.new_request(providers=0)
        self.advance(60)
        before = request.status_history.count()
        with patch(
            "service_requests.services.append_provider_matches",
            side_effect=OperationalError("private fixture detail"),
        ):
            response = self.retry(driver, request)
        self.assertEqual(response.status_code, 503)
        self.assertNotIn("private fixture detail", str(response.data))
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 1)
        self.assertEqual(request.status_history.count(), before)

    def test_distance_ranking_and_one_capability_per_provider(self):
        for coordinates, expected in (
            ((0, 0, 0, 0), 0),
            ((0, 0, 0, 1), 111.1949266),
            ((0, 179.9, 0, -179.9), 22.2389853),
        ):
            self.assertAlmostEqual(
                calculate_distance_km(*coordinates), expected, places=5
            )
        _, report, request, garages = self.new_request(providers=2)
        first, second = garages
        for provider in garages:
            ProviderProfile.objects.filter(pk=provider.pk).update(
                latitude="1.170000", service_radius_km=100
            )
        candidates = rank_provider_candidates(request)
        self.assertEqual(
            [c["provider_profile"].pk for c in candidates],
            sorted([first.pk, second.pk]),
        )
        ProviderProfile.objects.filter(pk=first.pk).update(latitude="1.180000")
        candidates = rank_provider_candidates(request)
        self.assertEqual(candidates[0]["provider_profile"].pk, second.pk)
        self.assertEqual(candidates[0]["match_score"], candidates[1]["match_score"])

        ProviderProfile.objects.filter(pk__in=[p.pk for p in garages]).update(
            latitude="1.000000", service_radius_km=15
        )
        with patch("matching.services.calculate_distance_km", return_value=14.999):
            self.assertEqual(len(rank_provider_candidates(request)), 2)
        with patch("matching.services.calculate_distance_km", return_value=15.0):
            self.assertEqual(len(rank_provider_candidates(request)), 2)
        with patch("matching.services.calculate_distance_km", return_value=15.001):
            self.assertEqual(rank_provider_candidates(request), [])

        general = ProviderCapability(
            provider_profile=first,
            issue_category=report.issue_category,
            fault_area=None,
            vehicle_type="car",
            supported_makes=["toyota"],
            supported_fuel_types=["petrol"],
            assistance_types=["assessment"],
        )
        general.full_clean()
        general.save()
        candidates = rank_provider_candidates(request)
        self.assertEqual(len(candidates), 2)
        self.assertNotEqual(
            next(
                c["matched_capability"].pk
                for c in candidates
                if c["provider_profile"].pk == first.pk
            ),
            general.pk,
        )

    def test_admin_cannot_erase_or_edit_offer_budget(self):
        _, _, request, _ = self.new_request()
        offer_admin = admin.site._registry[ProviderMatch]
        request_admin = admin.site._registry[ServiceRequest]
        self.assertFalse(offer_admin.has_delete_permission(None))
        self.assertFalse(request_admin.has_delete_permission(None, request))
        self.assertTrue(
            {"offer_number", "matching_round", "expires_at"}
            <= set(offer_admin.readonly_fields)
        )
        with self.assertRaises(PermissionDenied):
            request_admin.delete_queryset(
                None, ServiceRequest.objects.filter(pk=request.pk)
            )


class Phase6SQLiteConcurrencyTests(TransactionTestCase):
    serialized_rollback = True

    def setUp(self):
        fixtures.activate_references()

    def race(self, first, second):
        barrier = Barrier(2)

        def worker(action):
            close_old_connections()
            try:
                barrier.wait(timeout=5)
                action()
                return "committed"
            except OperationalError:
                return "database_conflict"
            except ServiceWorkflowError:
                return "workflow_conflict"
            finally:
                close_old_connections()

        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(worker, action) for action in (first, second)]
            return [future.result(timeout=30) for future in futures]

    def setup_request(self, *, expired=False):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        providers = [fixtures.make_capability(report)[0] for _ in range(2)]
        request = fixtures.stored_request(report)
        offers = generate_provider_matches(request)
        request.status = "matched"
        request.save(update_fields=["status"])
        if expired:
            request.provider_matches.update(
                expires_at=timezone.now() - timedelta(seconds=1)
            )
        return driver, request, providers, offers

    def test_two_acceptances_have_at_most_one_winner(self):
        _, request, providers, offers = self.setup_request()
        by_provider = {offer.provider_profile_id: offer for offer in offers}
        results = self.race(
            *[
                lambda p=p: accept_provider_match(by_provider[p.pk].pk, p.user)
                for p in providers
            ]
        )
        self.assertLessEqual(results.count("committed"), 1)
        self.assertLessEqual(
            request.provider_matches.filter(response_status="accepted").count(), 1
        )
        self.assertLessEqual(
            request.status_history.filter(status="accepted").count(), 1
        )

    def test_simultaneous_retries_advance_once_and_never_exceed_two_offers(self):
        driver, request, providers, _ = self.setup_request(expired=True)
        results = self.race(
            lambda: retry_provider_matching(request.pk, driver, 1),
            lambda: retry_provider_matching(request.pk, driver, 1),
        )
        request.refresh_from_db()
        self.assertEqual(request.matching_revision, 1 + results.count("committed"))
        self.assertLessEqual(results.count("committed"), 1)
        for provider in providers:
            self.assertLessEqual(
                request.provider_matches.filter(provider_profile=provider).count(),
                2,
            )

    def test_retry_cannot_revive_an_old_acceptance(self):
        driver, request, providers, offers = self.setup_request(expired=True)
        self.race(
            lambda: retry_provider_matching(request.pk, driver, 1),
            lambda: accept_provider_match(offers[0].pk, providers[0].user),
        )
        request.refresh_from_db()
        self.assertIsNone(request.accepted_provider_id)
        self.assertFalse(
            request.provider_matches.filter(response_status="accepted").exists()
        )

    def test_retry_cancel_preserves_consistent_terminal_state(self):
        driver, request, _, _ = self.setup_request(expired=True)
        self.race(
            lambda: retry_provider_matching(request.pk, driver, 1),
            lambda: cancel_driver_request(request.pk, driver),
        )
        request.refresh_from_db()
        if request.status == "cancelled":
            self.assertFalse(
                request.provider_matches.filter(response_status="pending").exists()
            )
        self.assertIsNone(request.accepted_provider_id)
        self.assertEqual(ServiceRequest.objects.count(), 1)
