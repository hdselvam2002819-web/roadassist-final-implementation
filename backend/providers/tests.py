from unittest.mock import patch

from django.db import OperationalError
from django.http import request
from django.urls import reverse
from rest_framework.test import APITestCase

from diagnostics.models import IssueCategory
from matching.services import (
    generate_provider_matches,
    rank_provider_candidates,
)
from service_requests import tests as fixtures
from vehicles.makes import canonical_make

from .models import ProviderCapability, ProviderProfile


class GarageCapabilityTests(APITestCase):
    def setUp(self):
        fixtures.activate_references()
        self.user = fixtures.make_user("provider")
        self.profile = ProviderProfile.objects.create(
            user=self.user,
            provider_type="garage",
            business_name="Fictional Garage",
            contact_number="0000000000",
            address="Fictional business address",
            city_or_area="Fixture area",
            latitude="1.000000",
            longitude="2.000000",
            service_radius_km=15,
        )
        self.category = IssueCategory.objects.get(code="starting_battery")
        self.other_category = IssueCategory.objects.get(code="tyres_wheels")
        self.client.force_authenticate(user=self.user)
        self.list_url = reverse("providers:provider-capability-list-create")
        self.batch_url = reverse("providers:provider-capability-batch")
        self.availability_url = reverse("providers:provider-availability")

    def _data(self, **changes):
        values = {
            "issue_category": self.category.pk,
            "vehicle_type": "car",
            "supported_makes": ["Toyota"],
            "supports_all_makes": False,
            "supported_fuel_types": ["petrol"],
            "assistance_types": ["assessment"],
        }
        values.update(changes)
        return values

    def _create(self, **changes):
        response = self.client.post(self.list_url, self._data(**changes), format="json")
        self.assertEqual(response.status_code, 201, response.data)
        return response.data

    def _approve(self):
        # Isolated test fixture representing an Admin approval.
        ProviderProfile.objects.filter(pk=self.profile.pk).update(is_verified=True)

    def _availability(self, enabled):
        return self.client.patch(
            self.availability_url,
            {"is_available": enabled},
            format="json",
        )

    def _detail(self, capability_id):
        return reverse(
            "providers:provider-capability-detail",
            kwargs={"pk": capability_id},
        )

    def _batch_data(self, category_ids):
        values = self._data()
        values.pop("issue_category")
        return {"issue_category_ids": category_ids, **values}

    def test_options_match_driver_choices_and_capitalize_fuels(self):
        response = self.client.get(reverse("providers:provider-capability-options"))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            [row["value"] for row in response.data["vehicle_types"]],
            ["car", "motorcycle", "van", "suv", "truck", "other"],
        )
        self.assertEqual(
            response.data["fuel_types"],
            [
                {"value": "petrol", "label": "Petrol"},
                {"value": "diesel", "label": "Diesel"},
                {"value": "hybrid", "label": "Hybrid"},
                {"value": "electric", "label": "Electric"},
            ],
        )

    def test_normalization_and_explicit_all_makes(self):
        self.assertEqual(canonical_make("  TOYOTA  "), "toyota")
        self.assertEqual(canonical_make("Land   Rover"), "land_rover")
        self.assertIsNone(canonical_make("Unknown manufacturer"))
        self.assertIsNone(canonical_make(""))

        first = self._create(supported_makes=[" TOYOTA "])
        self.assertEqual(first["supported_makes"], ["toyota"])

        response = self.client.post(
            self.list_url,
            self._data(
                supported_makes=["Toyota"],
                supports_all_makes=True,
            ),
            format="json",
        )
        self.assertEqual(response.status_code, 400)

        all_makes = self._create(
            supported_makes=[],
            supports_all_makes=True,
        )
        self.assertTrue(all_makes["supports_all_makes"])
        self.assertEqual(all_makes["supported_makes"], [])

    def test_empty_unknown_and_duplicate_make_declarations_are_rejected(self):
        for makes in ([], ["Unknown"], ["Toyota", " TOYOTA "]):
            with self.subTest(makes=makes):
                response = self.client.post(
                    self.list_url,
                    self._data(supported_makes=makes),
                    format="json",
                )
                self.assertEqual(response.status_code, 400)
        self.assertEqual(ProviderCapability.objects.count(), 0)

    def test_multiple_categories_are_saved_atomically(self):
        response = self.client.post(
            self.batch_url,
            self._batch_data([self.category.pk, self.other_category.pk]),
            format="json",
        )
        self.assertEqual(response.status_code, 201, response.data)
        self.assertEqual(len(response.data["capabilities"]), 2)
        self.assertEqual(
            set(self.profile.capabilities.values_list("issue_category_id", flat=True)),
            {self.category.pk, self.other_category.pk},
        )
        self.assertTrue(
            all(
                item.supported_makes == ["toyota"]
                for item in self.profile.capabilities.all()
            )
        )

    def test_batch_conflict_rolls_back_earlier_rows_and_readiness_changes(self):
        self._create()
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)
        before = self.profile.capabilities.count()

        # New category first, existing declaration second: proves rollback.
        response = self.client.post(
            self.batch_url,
            self._batch_data([self.other_category.pk, self.category.pk]),
            format="json",
        )
        self.assertEqual(response.status_code, 409)
        self.assertEqual(self.profile.capabilities.count(), before)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_duplicate_batch_categories_and_inactive_categories_are_rejected(self):
        response = self.client.post(
            self.batch_url,
            self._batch_data([self.category.pk, self.category.pk]),
            format="json",
        )
        self.assertEqual(response.status_code, 400)

        self.other_category.is_active = False
        self.other_category.save(update_fields=["is_active"])
        response = self.client.post(
            self.batch_url,
            self._batch_data([self.category.pk, self.other_category.pk]),
            format="json",
        )
        self.assertEqual(response.status_code, 400)
        self.assertEqual(self.profile.capabilities.count(), 0)

    def test_exact_duplicates_conflict_but_distinct_coverage_is_valid(self):
        self._create()
        duplicate = self.client.post(
            self.list_url,
            self._data(supported_makes=[" TOYOTA "]),
            format="json",
        )
        self.assertEqual(duplicate.status_code, 409)

        self._create(supported_makes=["Suzuki"])
        self._create(supported_fuel_types=["diesel"])
        self.assertEqual(self.profile.capabilities.count(), 3)

    def test_edit_preserves_business_approval_and_eligible_availability(self):
        item = self._create()
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)

        # Ordinary technical declarations are self-managed after business approval.
        response = self.client.patch(
            self._detail(item["id"]),
            {"supported_makes": ["Toyota", "Suzuki"]},
            format="json",
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.assertEqual(response.data["supported_makes"], ["suzuki", "toyota"])
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

        # Non-material notes edits should also leave approval and availability alone.
        response = self.client.patch(
            self._detail(item["id"]),
            {"notes": "Self-declared battery assessment"},
            format="json",
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_new_and_batch_capabilities_do_not_suspend_an_approved_garage(self):
        self._create()
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)

        # A new service declaration must not interrupt existing eligible offers.
        another = self._create(issue_category=self.other_category.pk)
        self.assertEqual(another["issue_category"], self.other_category.pk)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

        # Batch-adding a distinct scope is also non-disruptive.
        response = self.client.post(
            self.batch_url,
            self._batch_data([self.category.pk]),
            format="json",
        )
        # The original starting/battery scope is identical, so this is a conflict.
        self.assertEqual(response.status_code, 409)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

        # A different supported brand and existing category is a valid declaration.
        data = self._batch_data([self.category.pk])
        data["supported_makes"] = ["Honda"]
        response = self.client.post(self.batch_url, data, format="json")
        self.assertEqual(response.status_code, 201, response.data)
        self.assertEqual(len(response.data["capabilities"]), 1)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_last_capability_toggle_only_turns_off_availability(self):
        item = self._create()
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)

        # No qualifying active capability remains: availability must fail closed.
        response = self.client.patch(
            self._detail(item["id"]), {"is_active": False}, format="json"
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)
        self.assertEqual(self._availability(True).status_code, 400)

        # Re-enabling restores readiness but never silently turns availability ON.
        response = self.client.patch(
            self._detail(item["id"]), {"is_active": True}, format="json"
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertFalse(self.profile.is_available)
        self.assertEqual(self._availability(True).status_code, 200)

    def test_disabling_one_of_two_capabilities_keeps_garage_available(self):
        first = self._create()
        self._create(issue_category=self.other_category.pk)
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)

        response = self.client.patch(
            self._detail(first["id"]), {"is_active": False}, format="json"
        )
        self.assertEqual(response.status_code, 200, response.data)
        self.profile.refresh_from_db()
        self.assertTrue(self.profile.is_verified)
        self.assertTrue(self.profile.is_available)

    def test_setup_completion_is_separate_from_approval(self):
        self._create()
        response = self.client.get(reverse("providers:provider-profile"))
        readiness = response.data["readiness"]
        self.assertTrue(readiness["setup_complete"])
        self.assertFalse(readiness["approved"])
        self.assertFalse(readiness["can_be_available"])
        self.assertEqual(readiness["blockers"], ["admin_approval"])
        self.assertEqual(self._availability(True).status_code, 400)

    def test_backend_availability_checks_and_off_remain_authoritative(self):
        self._create()
        self._approve()
        self.assertEqual(self._availability(True).status_code, 200)

        for changes in (
            {"is_verified": False},
            {"is_active": False},
            {"latitude": None, "longitude": None},
            {"provider_type": "towing"},
        ):
            with self.subTest(changes=changes):
                original = {key: getattr(self.profile, key) for key in changes}
                ProviderProfile.objects.filter(pk=self.profile.pk).update(**changes)
                self.assertEqual(self._availability(True).status_code, 400)
                self.assertEqual(self._availability(False).status_code, 200)
                ProviderProfile.objects.filter(pk=self.profile.pk).update(**original)

    def test_provider_cannot_enable_emergency_or_manage_foreign_capability(self):
        item = self._create()
        response = self.client.patch(
            self._detail(item["id"]),
            {"can_handle_emergency": True},
            format="json",
        )
        self.assertEqual(response.status_code, 400)
        capability = ProviderCapability.objects.get(pk=item["id"])
        self.assertFalse(capability.can_handle_emergency)

        self.client.force_authenticate(user=fixtures.make_user("provider"))
        response = self.client.patch(
            self._detail(item["id"]),
            {"is_active": False},
            format="json",
        )
        self.assertEqual(response.status_code, 404)
        capability.refresh_from_db()
        self.assertTrue(capability.is_active)

    def test_non_provider_and_non_garage_setup_are_rejected(self):
        response = self.client.patch(
            reverse("providers:provider-profile"),
            {"provider_type": "mechanic"},
            format="json",
        )
        self.assertEqual(response.status_code, 400)

        for role in ("driver", "admin"):
            self.client.force_authenticate(user=fixtures.make_user(role))
            self.assertEqual(self.client.get(self.list_url).status_code, 403)
        self.client.force_authenticate(user=None)
        self.assertEqual(self.client.get(self.list_url).status_code, 401)

    def test_late_batch_failure_is_safe_and_not_retried(self):
        with patch(
            "providers.views.save_capability_batch",
            side_effect=OperationalError("private database detail"),
        ) as submit:
            response = self.client.post(
                self.batch_url,
                self._batch_data([self.category.pk]),
                format="json",
            )
        self.assertEqual(response.status_code, 503)
        self.assertNotIn("private database detail", str(response.data))
        self.assertEqual(submit.call_count, 1)


class GarageMakeMatchingTests(APITestCase):
    def setUp(self):
        fixtures.activate_references()

    def test_matching_uses_make_and_all_makes_without_accepting_unknown_names(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        request = fixtures.stored_request(report)
        provider, capability = fixtures.make_capability(report)

        vehicle.make = "  TOYOTA "
        vehicle.save(update_fields=["make"])
        request.refresh_from_db()
        self.assertEqual(len(rank_provider_candidates(request)), 1)

        capability.supported_makes = ["suzuki"]
        capability.save()
        self.assertEqual(rank_provider_candidates(request), [])

        capability.supported_makes = []
        capability.supports_all_makes = True
        capability.save()
        self.assertEqual(len(rank_provider_candidates(request)), 1)

        vehicle.make = "Unknown manufacturer"
        vehicle.save(update_fields=["make"])
        request.refresh_from_db()
        self.assertEqual(rank_provider_candidates(request), [])

    def test_unrecorded_brands_do_not_match(self):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        request = fixtures.stored_request(report)
        _, capability = fixtures.make_capability(report)
        capability.supported_makes = []
        capability.supports_all_makes = False
        capability.save()
        self.assertIsNone(capability.declaration_key)
        self.assertEqual(generate_provider_matches(request), [])

    def test_each_driver_vehicle_type_matches_only_its_declared_type(self):
        for vehicle_type in ("car", "motorcycle", "van", "suv", "truck", "other"):
            with self.subTest(vehicle_type=vehicle_type):
                driver, vehicle = fixtures.make_driver_vehicle()
                vehicle.vehicle_type = vehicle_type
                vehicle.save(update_fields=["vehicle_type"])
                # Legacy report avoids inventing diagnostic applicability
                # for a vehicle type; matching still tests exact type.
                report = fixtures.make_legacy_report(driver, vehicle)
                request = fixtures.stored_request(report, legacy=True)
                provider, capability = fixtures.make_capability(
                    report, vehicle_type=vehicle_type
                )
                matches = generate_provider_matches(request)
                self.assertEqual(
                    [item.matched_capability_id for item in matches],
                    [capability.pk],
                )
                capability.vehicle_type = "van" if vehicle_type == "car" else "car"
                capability.save()
                self.assertEqual(rank_provider_candidates(request), [])

    def test_business_type_changes_do_not_turn_historical_non_garages_into_garages(
        self,
    ):
        driver, vehicle = fixtures.make_driver_vehicle()
        report = fixtures.make_report(driver, vehicle)
        request = fixtures.stored_request(report)
        provider, _ = fixtures.make_capability(report)
        ProviderProfile.objects.filter(pk=provider.pk).update(provider_type="towing")
        self.assertEqual(generate_provider_matches(request), [])
        provider.refresh_from_db()
        self.assertEqual(provider.provider_type, "towing")
