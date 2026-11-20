
from statistics import mean, median
from time import perf_counter

from django.db import transaction

from diagnostics.models import FaultArea, IssueCategory
from providers.models import ProviderCapability
from service_requests import tests as fixtures

from .models import ProviderMatch
from .services import generate_provider_matches
from .tests import ProviderMatchingSafetyTests


class MatchingResponseTimeBenchmark(ProviderMatchingSafetyTests):

    def test_20_matching_runs(self):
        # Reuse the existing matching test fixtures.
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        request = fixtures.stored_request(report)

        # One garage that should qualify.
        _, winner = fixtures.make_capability(report)

        wrong_category = IssueCategory.objects.get(
            code="tyres_wheels"
        )

        wrong_fault = FaultArea.objects.get(
            issue_category=report.issue_category,
            code="starter_circuit",
        )

        # Garages that should not qualify.
        unsuitable = (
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
            {"profile_values": {
                "latitude": None,
                "longitude": None,
            }},
        )

        for options in unsuitable:
            fixtures.make_capability(report, **options)

        # A disabled capability.
        _, inactive = fixtures.make_capability(report)
        ProviderCapability.objects.filter(
            pk=inactive.pk
        ).update(is_active=False)

        # An inactive provider account.
        provider, _ = fixtures.make_capability(report)
        fixtures.User.objects.filter(
            pk=provider.user_id
        ).update(is_active=False)

        # An account with an invalid provider role.
        provider, _ = fixtures.make_capability(report)
        fixtures.User.objects.filter(
            pk=provider.user_id
        ).update(role="driver")

        def run_matching_once():
            # Restore the original request state.
            request.refresh_from_db()

            # Each run starts without previously saved matches.
            self.assertFalse(
                ProviderMatch.objects.filter(
                    service_request=request
                ).exists()
            )

            with transaction.atomic():
                start = perf_counter()

                matches = generate_provider_matches(request)

                elapsed_ms = (
                    perf_counter() - start
                ) * 1000

                # Check the correct garage was selected.
                self.assertEqual(
                    [match.matched_capability_id for match in matches],
                    [winner.pk],
                )

                self.assertEqual(matches[0].rank, 1)

                # Roll back generated offers so the next
                # measurement starts from the same conditions.
                transaction.set_rollback(True)

            return elapsed_ms

        # Warm-up run, excluded from measurements.
        run_matching_once()

        times = []

        for number in range(1, 21):
            elapsed_ms = run_matching_once()
            times.append(elapsed_ms)

            print(
                f"RT05 Request {number:02d}: "
                f"{elapsed_ms:.2f} ms"
            )

        print("\n===== RT05 RESULTS =====")
        print(f"Successful matching runs: {len(times)}/20")
        print(f"Average: {mean(times):.2f} ms")
        print(f"Median: {median(times):.2f} ms")
        print(f"Fastest: {min(times):.2f} ms")
        print(f"Slowest: {max(times):.2f} ms")
        print("========================\n")
