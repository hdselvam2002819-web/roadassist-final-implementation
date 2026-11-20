
from django.db import transaction
from rest_framework.test import APITestCase

from diagnostics.models import FaultArea, IssueCategory
from providers.models import ProviderCapability
from service_requests import tests as fixtures

from .models import ProviderMatch
from .services import generate_provider_matches


class MatchingAccuracyEvaluation(APITestCase):

    def setUp(self):
        fixtures.activate_references()

    def test_30_matching_scenarios(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)

        wrong_category = IssueCategory.objects.get(
            code="tyres_wheels"
        )

        wrong_fault = FaultArea.objects.get(
            issue_category=report.issue_category,
            code="starter_circuit",
        )

        # Each condition describes an unsuitable garage.
        conditions = [
            ("Wrong fuel", {"fuels": ["diesel"]}, None),
            ("No fuel capability", {"fuels": []}, None),
            ("Wrong assistance type", {"services": ["recovery"]}, None),
            ("No assistance type", {"services": []}, None),
            ("Wrong vehicle type", {"vehicle_type": "motorcycle"}, None),
            ("Wrong issue category", {
                "category": wrong_category,
                "fault": None,
            }, None),
            ("Wrong fault area", {"fault": wrong_fault}, None),
            ("Inactive garage", {
                "profile_values": {"is_active": False},
            }, None),
            ("Unverified garage", {
                "profile_values": {"is_verified": False},
            }, None),
            ("Unavailable garage", {
                "profile_values": {"is_available": False},
            }, None),
            ("Outside matching radius", {
                "profile_values": {"latitude": "1.500000"},
            }, None),
            ("Missing garage coordinates", {
                "profile_values": {
                    "latitude": None,
                    "longitude": None,
                },
            }, None),
            ("Inactive capability", {}, "inactive_capability"),
            ("Inactive provider account", {}, "inactive_account"),
            ("Incorrect account role", {}, "wrong_role"),
        ]

        total = 0
        correct = 0
        false_inclusions = 0
        missed_suitable = 0

        print("\n===== MATCHING ACCURACY EVALUATION =====")

        for label, options, special in conditions:
            for include_suitable in (False, True):
                scenario = (
                    f"{label} - "
                    + ("with suitable garage" if include_suitable
                       else "unsuitable garage only")
                )

                with self.subTest(scenario=scenario):
                    # Each scenario starts with no previous offers.
                    # All created records are rolled back afterwards.
                    with transaction.atomic():
                        request = fixtures.stored_request(report)

                        provider, bad_capability = (
                            fixtures.make_capability(report, **options)
                        )

                        if special == "inactive_capability":
                            ProviderCapability.objects.filter(
                                pk=bad_capability.pk
                            ).update(is_active=False)

                        elif special == "inactive_account":
                            fixtures.User.objects.filter(
                                pk=provider.user_id
                            ).update(is_active=False)

                        elif special == "wrong_role":
                            fixtures.User.objects.filter(
                                pk=provider.user_id
                            ).update(role="driver")

                        expected = []

                        if include_suitable:
                            _, good_capability = (
                                fixtures.make_capability(report)
                            )
                            expected = [good_capability.pk]

                        matches = generate_provider_matches(request)

                        actual = [
                            match.matched_capability_id
                            for match in matches
                        ]

                        total += 1
                        passed = actual == expected

                        if passed:
                            correct += 1

                        if bad_capability.pk in actual:
                            false_inclusions += 1

                        if include_suitable:
                            if good_capability.pk not in actual:
                                missed_suitable += 1

                        print(
                            f"MA01 Scenario {total:02d}: "
                            f"{'PASS' if passed else 'FAIL'} "
                            f"- {scenario}"
                        )

                        self.assertEqual(
                            actual,
                            expected,
                            f"Unexpected matching result: {scenario}"
                        )

                        self.assertEqual(
                            ProviderMatch.objects.filter(
                                service_request=request
                            ).count(),
                            len(expected),
                        )

                        # Remove this scenario's request and garages.
                        transaction.set_rollback(True)

        accuracy = correct / total * 100

        print("\n===== MA01 RESULTS =====")
        print(f"Total scenarios: {total}")
        print(f"Correct scenarios: {correct}")
        print(f"Incorrect scenarios: {total - correct}")
        print(f"Scenario accuracy: {accuracy:.2f}%")
        print(f"False inclusions: {false_inclusions}")
        print(f"Missed suitable garages: {missed_suitable}")
        print("========================\n")

        self.assertEqual(total, 30)
        self.assertEqual(correct, total)
        self.assertEqual(false_inclusions, 0)
        self.assertEqual(missed_suitable, 0)
