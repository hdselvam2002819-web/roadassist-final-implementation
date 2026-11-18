import sqlite3
from copy import deepcopy
from unittest.mock import PropertyMock, patch

from django.contrib.auth import get_user_model
from django.db import (
    DatabaseError,
    IntegrityError,
    OperationalError,
    connection,
    transaction,
)
from django.urls import reverse
from django.utils import timezone
from rest_framework.test import APITestCase

from service_requests.models import ServiceRequest
from vehicles.models import Vehicle

from . import services
from .models import (
    FaultArea,
    IssueCategory,
    IssueReport,
    TroubleshootingRule,
)
from .questionnaire import CATEGORY_LABELS, QUESTIONNAIRE_VERSION, get_questions

User = get_user_model()
SUBMISSION_ID = "11111111-1111-4111-8111-111111111111"


class StructuredDiagnosticsAPITests(APITestCase):
    @classmethod
    def setUpTestData(cls):
        # These records must be supplied by the real data migration.
        # Do not silently recreate missing migration data in the tests.
        cls.categories = {
            code: IssueCategory.objects.get(code=code) for code in CATEGORY_LABELS
        }

        cls.driver = cls._make_user("api_driver_a", "driver")
        cls.other_driver = cls._make_user("api_driver_b", "driver")
        cls.provider = cls._make_user("api_provider", "provider")
        cls.administrator = cls._make_user("api_admin", "admin")

        cls.vehicle = cls._make_vehicle(cls.driver, "API-A-001")
        cls.foreign_vehicle = cls._make_vehicle(cls.other_driver, "API-B-001")
        cls.inactive_vehicle = cls._make_vehicle(
            cls.driver, "API-A-002", is_active=False
        )

        cls.legacy_category = IssueCategory.objects.create(
            name="API legacy starting problem",
            code=None,
            is_active=True,
        )

    @staticmethod
    def _make_user(username, role):
        return User.objects.create_user(
            username=username,
            email=f"{username}@example.test",
            password=None,
            phone_number="0000000000",
            role=role,
            is_email_verified=True,
        )

    @staticmethod
    def _make_vehicle(driver, registration_number, **overrides):
        fields = {
            "driver": driver,
            "registration_number": registration_number,
            "make": "Fictional",
            "model": "Test vehicle",
            "year": 2022,
            "vehicle_type": "car",
            "fuel_type": "petrol",
            "is_active": True,
        }
        fields.update(overrides)
        return Vehicle.objects.create(**fields)

    def setUp(self):
        self.categories_url = reverse("diagnostics:structured-category-list")
        self.questions_url = reverse("diagnostics:structured-questions")
        self.submit_url = reverse("diagnostics:structured-troubleshoot")
        self.history_url = reverse("diagnostics:report-list")
        self.legacy_url = reverse("diagnostics:troubleshoot")

        self.client.force_authenticate(user=self.driver)

    def _activate_references(self):
        # These updates occur in the isolated test database only.
        codes = tuple(CATEGORY_LABELS)
        category_count = IssueCategory.objects.filter(code__in=codes).update(
            is_active=True
        )
        fault_count = FaultArea.objects.filter(
            issue_category__code__in=codes,
            code__isnull=False,
        ).update(is_active=True)

        self.assertEqual(category_count, 6)
        self.assertEqual(fault_count, 19)

    def _payload(self, **overrides):
        payload = {
            "submission_id": SUBMISSION_ID,
            "questionnaire_version": QUESTIONNAIRE_VERSION,
            "vehicle_id": self.vehicle.pk,
            "category_code": "starting_battery",
            "description": ("Previously heard clicking and saw weak dashboard lights."),
            "answers": {
                "smoke_or_fire": "no",
                "suspected_fuel_leak": "no",
                "braking_loss": "no",
                "steering_loss": "no",
                "overheating": "no",
                "stop_warning": "no",
                "starting_clicks": "yes",
                "weak_lights": "yes",
            },
        }
        payload.update(overrides)
        return payload

    def _post(self, payload=None):
        return self.client.post(
            self.submit_url,
            self._payload() if payload is None else payload,
            format="json",
        )

    def _created_report(self, payload=None):
        response = self._post(payload)
        self.assertEqual(response.status_code, 201, response.data)
        return IssueReport.objects.get(pk=response.data["issue_report_id"])

    def _detail_url(self, report):
        return reverse("diagnostics:report-detail", kwargs={"pk": report.pk})

    def _outcome_url(self, report):
        return reverse("diagnostics:report-outcome", kwargs={"pk": report.pk})

    def _assert_private(self, response, fingerprint=None):
        text = response.content.decode("utf-8")
        self.assertNotIn("submission_fingerprint", text)
        if fingerprint is not None:
            self.assertNotIn(fingerprint, text)

    def _make_assistance_request(self, report):
        # An explicit fixture, not an automatic diagnostics side effect.
        request = ServiceRequest(
            issue_report=report,
            driver=report.driver,
            vehicle=report.vehicle,
            issue_category=report.issue_category,
            possible_fault_area=report.possible_fault_area,
            breakdown_address="Fictional test location",
            breakdown_latitude="1.000000",
            breakdown_longitude="2.000000",
            urgency_level="medium",
            status=ServiceRequest.Status.REQUESTED,
        )
        request.full_clean()
        request.save()

        report.assistance_requested = True
        report.save(update_fields=["assistance_requested"])
        return request

    def test_structured_endpoints_require_authenticated_driver(self):
        endpoints = (
            ("get", self.categories_url, {}),
            (
                "get",
                self.questions_url,
                {
                    "vehicle_id": self.vehicle.pk,
                    "category_code": "starting_battery",
                },
            ),
            ("post", self.submit_url, self._payload()),
        )

        for actor, expected in (
            (None, 401),
            (self.provider, 403),
            (self.administrator, 403),
        ):
            self.client.force_authenticate(user=actor)
            for method, url, data in endpoints:
                with self.subTest(actor=actor, method=method, url=url):
                    response = getattr(self.client, method)(url, data, format="json")
                    self.assertEqual(response.status_code, expected, response.data)
                    if actor is None:
                        self.assertIn("WWW-Authenticate", response)
                    self._assert_private(response)

        self.assertEqual(IssueReport.objects.count(), 0)
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_inactive_canonical_references_are_not_available(self):
        self.assertFalse(
            IssueCategory.objects.filter(
                code__in=tuple(CATEGORY_LABELS), is_active=True
            ).exists()
        )

        response = self.client.get(self.categories_url)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.data, [])

        response = self.client.get(
            self.questions_url,
            {
                "vehicle_id": self.vehicle.pk,
                "category_code": "starting_battery",
            },
        )
        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.data["code"], "category_unavailable")

        response = self._post()
        self.assertEqual(response.status_code, 404)
        self.assertFalse(response.data["persistence_confirmed"])
        self.assertEqual(IssueReport.objects.count(), 0)
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_active_categories_and_vehicle_applicable_questions(self):
        self._activate_references()
        IssueCategory.objects.create(
            name="API unsupported future category",
            code="future_unknown",
            is_active=True,
        )

        response = self.client.get(self.categories_url)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            {item["code"] for item in response.data},
            set(CATEGORY_LABELS),
        )
        self.assertEqual(len(response.data), 6)
        self.assertNotIn(
            self.legacy_category.pk,
            {item["id"] for item in response.data},
        )

        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            with self.subTest(fuel=fuel):
                self.vehicle.fuel_type = fuel
                self.vehicle.save(update_fields=["fuel_type"])

                response = self.client.get(
                    self.questions_url,
                    {
                        "vehicle_id": self.vehicle.pk,
                        "category_code": "starting_battery",
                    },
                )
                self.assertEqual(response.status_code, 200, response.data)
                self.assertEqual(
                    response.data["questionnaire_version"],
                    QUESTIONNAIRE_VERSION,
                )
                self.assertEqual(response.data["vehicle_id"], self.vehicle.pk)
                self.assertEqual(response.data["fuel_type"], fuel)

                questions = response.data["questions"]
                routine_ids = {
                    item["id"] for item in questions if not item["safety_critical"]
                }
                safety_ids = {
                    item["id"] for item in questions if item["safety_critical"]
                }

                electrified = fuel in {"hybrid", "electric"}
                self.assertEqual(
                    routine_ids,
                    (
                        {"ready_failure", "weak_lights"}
                        if electrified
                        else {"starting_clicks", "weak_lights"}
                    ),
                )
                self.assertEqual("electrical_danger" in safety_ids, electrified)
                self.assertEqual(
                    "suspected_fuel_leak" in safety_ids,
                    fuel != "electric",
                )

        self.assertEqual(IssueReport.objects.count(), 0)

    def test_version_two_cooling_and_steering_question_payloads(self):
        self._activate_references()
        self.assertEqual(QUESTIONNAIRE_VERSION, "2")

        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            self.vehicle.fuel_type = fuel
            self.vehicle.save(update_fields=["fuel_type"])
            for category, expected in (
                (
                    "cooling_overheating",
                    {"low_coolant_message", "other_cooling_warning"},
                ),
                (
                    "brakes_steering",
                    {"braking_noise_or_vibration", "steering_loose_or_vibration"},
                ),
            ):
                with self.subTest(fuel=fuel, category=category):
                    response = self.client.get(
                        self.questions_url,
                        {"vehicle_id": self.vehicle.pk, "category_code": category},
                    )
                    self.assertEqual(response.status_code, 200, response.data)
                    self.assertEqual(response.data["questionnaire_version"], "2")
                    routine = {
                        item["id"]
                        for item in response.data["questions"]
                        if not item["safety_critical"]
                    }
                    self.assertEqual(routine, expected)
                    for item in response.data["questions"]:
                        self.assertEqual(
                            [choice["value"] for choice in item["choices"]],
                            ["yes", "no", "unsure"],
                        )

    def test_foreign_inactive_and_missing_vehicles_are_rejected(self):
        self._activate_references()

        for vehicle_id in (
            self.foreign_vehicle.pk,
            self.inactive_vehicle.pk,
            9223372036854775807,
        ):
            with self.subTest(vehicle_id=vehicle_id):
                response = self.client.get(
                    self.questions_url,
                    {
                        "vehicle_id": vehicle_id,
                        "category_code": "starting_battery",
                    },
                )
                self.assertEqual(response.status_code, 404)
                self.assertEqual(response.data["code"], "vehicle_unavailable")

                response = self._post(self._payload(vehicle_id=vehicle_id))
                self.assertEqual(response.status_code, 404)
                self.assertEqual(response.data["code"], "vehicle_unavailable")

        self.assertEqual(IssueReport.objects.count(), 0)

    def test_routine_submission_saves_one_snapshot_without_assistance(self):
        self._activate_references()
        response = self._post()

        self.assertEqual(response.status_code, 201, response.data)
        self.assertTrue(response.data["persistence_confirmed"])
        self.assertFalse(response.data["replayed"])
        self.assertEqual(IssueReport.objects.count(), 1)
        self.assertEqual(ServiceRequest.objects.count(), 0)

        report = IssueReport.objects.get()
        snapshot = report.diagnostic_snapshot

        self.assertEqual(report.driver_id, self.driver.pk)
        self.assertEqual(report.vehicle_id, self.vehicle.pk)
        self.assertEqual(report.issue_category.code, "starting_battery")
        self.assertEqual(report.possible_fault_area.code, "low_voltage_starting")
        self.assertIsNone(report.matched_rule_id)
        self.assertEqual(str(report.submission_id), SUBMISSION_ID)
        self.assertRegex(report.submission_fingerprint, r"\A[0-9a-f]{64}\Z")
        self.assertEqual(report.troubleshooting_status, "guidance_shown")
        self.assertFalse(report.is_resolved)
        self.assertFalse(report.assistance_requested)

        self.assertEqual(snapshot["primary_decision"]["code"], "R01")
        self.assertEqual(snapshot["snapshot_schema_version"], 1)
        self.assertEqual(snapshot["submission_id"], SUBMISSION_ID)
        self.assertEqual(snapshot["symptoms"], "")
        self.assertEqual(snapshot["answers"], self._payload()["answers"])
        self.assertEqual(
            snapshot["accepted_references"]["vehicle"]["id"],
            self.vehicle.pk,
        )
        for field in (
            "troubleshooting_result",
            "recommended_action",
            "safety_warning",
            "severity_level",
        ):
            self.assertEqual(getattr(report, field), snapshot[field])

        body = response.data["issue_report"]
        self.assertEqual(body["diagnostic_snapshot"], snapshot)
        self.assertEqual(
            body["assistance_requirements"],
            snapshot["assistance_requirements"],
        )
        self.assertTrue(body["requires_assistance"])
        self.assertFalse(snapshot["driving_safety_confirmed"])
        self._assert_private(response, report.submission_fingerprint)

    def test_safety_override_saves_effective_and_original_categories(self):
        self._activate_references()
        response = self._post(self._payload(answers={"braking_loss": "yes"}))
        self.assertEqual(response.status_code, 201, response.data)

        report = IssueReport.objects.get()
        snapshot = report.diagnostic_snapshot

        self.assertEqual(report.issue_category.code, "brakes_steering")
        self.assertEqual(report.possible_fault_area.code, "braking_system")
        self.assertEqual(report.severity_level, "emergency")
        self.assertEqual(snapshot["primary_decision"]["code"], "S03")
        self.assertEqual(snapshot["evaluation_source"], "safety_override")
        self.assertEqual(snapshot["reported_category_code"], "starting_battery")
        self.assertEqual(snapshot["effective_category_code"], "brakes_steering")
        self.assertTrue(snapshot["category_reclassified"])
        self.assertEqual(
            snapshot["accepted_references"]["selected_category"]["id"],
            self.categories["starting_battery"].pk,
        )
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_new_routine_results_save_references_and_replay(self):
        self._activate_references()
        cases = (
            (
                "cooling_overheating",
                {"other_cooling_warning": "yes"},
                "R05",
                "cooling_system",
            ),
            (
                "brakes_steering",
                {"steering_loose_or_vibration": "yes"},
                "R15",
                "steering_system",
            ),
            (
                "brakes_steering",
                {
                    "braking_noise_or_vibration": "yes",
                    "steering_loose_or_vibration": "yes",
                },
                "R16",
                None,
            ),
        )

        for index, (category, routine, code, fault_code) in enumerate(cases, start=1):
            with self.subTest(rule=code):
                answers = {
                    question.code: "no"
                    for question in get_questions(
                        category_code=category, vehicle_type="car", fuel_type="petrol"
                    )
                    if question.safety_critical
                }
                answers.update(routine)
                payload = self._payload(
                    submission_id=f"22222222-2222-4222-8222-{index:012d}",
                    category_code=category,
                    answers=answers,
                )
                response = self._post(payload)
                self.assertEqual(response.status_code, 201, response.data)
                report = IssueReport.objects.get(pk=response.data["issue_report_id"])
                snapshot = deepcopy(report.diagnostic_snapshot)
                self.assertEqual(snapshot["primary_decision"]["code"], code)
                self.assertEqual(report.issue_category.code, category)
                self.assertEqual(
                    (
                        report.possible_fault_area.code
                        if report.possible_fault_area
                        else None
                    ),
                    fault_code,
                )
                self.assertEqual(report.severity_level, "high")
                self.assertEqual(snapshot["questionnaire_version"], "2")
                self.assertEqual(snapshot["snapshot_schema_version"], 1)
                self.assertEqual(
                    snapshot["assistance_requirements"]["requires_general_assessment"],
                    code == "R16",
                )
                response = self._post(payload)
                self.assertEqual(response.status_code, 200, response.data)
                self.assertTrue(response.data["replayed"])
                self.assertEqual(
                    response.data["issue_report"]["diagnostic_snapshot"], snapshot
                )

        self.assertEqual(IssueReport.objects.count(), len(cases))
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_replay_skips_evaluation_after_archival_and_version_change(self):
        self._activate_references()
        payload = self._payload()
        report = self._created_report(payload)
        original_snapshot = deepcopy(report.diagnostic_snapshot)

        Vehicle.objects.filter(pk=self.vehicle.pk).update(is_active=False)
        IssueCategory.objects.filter(code__in=tuple(CATEGORY_LABELS)).update(
            is_active=False
        )
        FaultArea.objects.filter(
            issue_category__code__in=tuple(CATEGORY_LABELS)
        ).update(is_active=False)

        with (
            patch("diagnostics.rule_engine.QUESTIONNAIRE_VERSION", "next"),
            patch(
                "diagnostics.services.evaluate_questionnaire",
                side_effect=AssertionError("Replay must not evaluate"),
            ) as evaluate,
        ):
            response = self._post(payload)
            evaluate.assert_not_called()

        self.assertEqual(response.status_code, 200, response.data)
        self.assertTrue(response.data["replayed"])
        self.assertEqual(response.data["issue_report_id"], report.pk)
        self.assertEqual(
            response.data["issue_report"]["diagnostic_snapshot"],
            original_snapshot,
        )
        self.assertEqual(IssueReport.objects.count(), 1)

    def test_preexisting_v1_submission_replays_after_v2_cutover(self):
        self._activate_references()
        old_payload = self._payload(questionnaire_version="1")
        with patch("diagnostics.rule_engine.QUESTIONNAIRE_VERSION", "1"):
            response = self._post(old_payload)
        self.assertEqual(response.status_code, 201, response.data)
        report = IssueReport.objects.get(pk=response.data["issue_report_id"])
        original_snapshot = deepcopy(report.diagnostic_snapshot)
        self.assertEqual(original_snapshot["questionnaire_version"], "1")

        response = self._post(old_payload)
        self.assertEqual(response.status_code, 200, response.data)
        self.assertTrue(response.data["replayed"])
        self.assertEqual(
            response.data["issue_report"]["diagnostic_snapshot"], original_snapshot
        )

        fresh_old_payload = self._payload(
            submission_id="33333333-3333-4333-8333-333333333333",
            questionnaire_version="1",
        )
        response = self._post(fresh_old_payload)
        self.assertEqual(response.status_code, 409, response.data)
        self.assertEqual(response.data["code"], "invalid_questionnaire")
        self.assertEqual(IssueReport.objects.count(), 1)

    def test_changed_payload_under_same_uuid_is_a_conflict(self):
        self._activate_references()
        report = self._created_report()
        original_snapshot = deepcopy(report.diagnostic_snapshot)

        with patch("diagnostics.services.evaluate_questionnaire") as evaluate:
            response = self._post(
                self._payload(description="A different reported incident.")
            )
            evaluate.assert_not_called()

        self.assertEqual(response.status_code, 409)
        self.assertEqual(response.data["code"], "submission_conflict")
        self.assertFalse(response.data["persistence_confirmed"])
        report.refresh_from_db()
        self.assertEqual(report.diagnostic_snapshot, original_snapshot)
        self.assertEqual(IssueReport.objects.count(), 1)
        self._assert_private(response, report.submission_fingerprint)

    def test_uuid_scope_and_report_account_isolation(self):
        self._activate_references()
        report_a = self._created_report()
        snapshot_a = deepcopy(report_a.diagnostic_snapshot)

        self.client.force_authenticate(user=self.other_driver)
        report_b = self._created_report(
            self._payload(vehicle_id=self.foreign_vehicle.pk)
        )
        self.assertNotEqual(report_a.pk, report_b.pk)
        self.assertEqual(report_a.submission_id, report_b.submission_id)
        self.assertEqual(report_b.driver_id, self.other_driver.pk)

        response = self.client.get(self.history_url)
        self.assertEqual(response.status_code, 200)
        self.assertEqual({item["id"] for item in response.data}, {report_b.pk})
        self.assertEqual(self.client.get(self._detail_url(report_a)).status_code, 404)
        self.assertEqual(
            self.client.patch(
                self._outcome_url(report_a),
                {"outcome": "resolved"},
                format="json",
            ).status_code,
            404,
        )

        self.client.force_authenticate(user=self.driver)
        response = self.client.get(self._detail_url(report_a))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.data["diagnostic_snapshot"], snapshot_a)
        self.assertEqual(self.client.get(self._detail_url(report_b)).status_code, 404)
        report_a.refresh_from_db()
        self.assertEqual(report_a.troubleshooting_status, "guidance_shown")
        self.assertFalse(report_a.is_resolved)
        self._assert_private(response, report_a.submission_fingerprint)

    def test_strict_required_types_and_client_controlled_fields(self):
        self._activate_references()
        cases = []

        for required in (
            "submission_id",
            "questionnaire_version",
            "vehicle_id",
            "category_code",
            "answers",
            "description",
        ):
            payload = self._payload()
            del payload[required]
            cases.append((f"missing:{required}", payload))

        for field, value in (
            ("driver_id", self.other_driver.pk),
            ("driver", self.other_driver.pk),
            ("severity_level", "low"),
            ("possible_fault_area_id", 1),
            ("matched_rule", 1),
            ("diagnostic_snapshot", {}),
            ("submission_fingerprint", "client-controlled"),
            ("vehicle_type", "truck"),
            ("fuel_type", "electric"),
            ("issue_category_id", self.legacy_category.pk),
        ):
            cases.append((field, self._payload(**{field: value})))

        for field, value in (
            ("submission_id", "not-a-uuid"),
            ("vehicle_id", True),
            ("vehicle_id", str(self.vehicle.pk)),
            ("vehicle_id", 1.0),
            ("questionnaire_version", 1),
            ("answers", []),
            ("answers", {"weak_lights": "maybe"}),
            ("description", "   "),
            ("symptoms", 123),
        ):
            cases.append(
                (
                    f"invalid:{field}:{value!r}",
                    self._payload(
                        **{
                            field: value,
                        }
                    ),
                )
            )

        with patch("diagnostics.services.evaluate_questionnaire") as evaluate:
            for label, payload in cases:
                with self.subTest(case=label):
                    response = self._post(payload)
                    self.assertEqual(response.status_code, 400, response.data)
                    self.assertEqual(response.data["code"], "invalid_request")
                    self.assertFalse(response.data["persistence_confirmed"])
                    self._assert_private(response)
            evaluate.assert_not_called()

        self.assertEqual(IssueReport.objects.count(), 0)

    def test_json_version_and_answer_validation_errors(self):
        self._activate_references()

        response = self.client.post(
            self.submit_url,
            data='{"private_input_marker":',
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 400)
        self.assertEqual(response.data["code"], "invalid_json")
        self.assertNotIn("private_input_marker", response.content.decode())

        response = self.client.post(
            self.submit_url,
            {"description": "Not a JSON request"},
            format="multipart",
        )
        self.assertEqual(response.status_code, 415)
        self.assertEqual(response.data["code"], "unsupported_media_type")

        unknown_answers = self._payload()["answers"]
        unknown_answers["unknown_question"] = "yes"
        missing_safety = self._payload()["answers"]
        del missing_safety["braking_loss"]

        for payload, expected in (
            (self._payload(questionnaire_version="retired"), 409),
            (self._payload(questionnaire_version="1"), 409),
            (self._payload(answers=unknown_answers), 400),
            (self._payload(answers=missing_safety), 400),
        ):
            with self.subTest(payload=payload):
                response = self._post(payload)
                self.assertEqual(response.status_code, expected, response.data)
                self.assertEqual(response.data["code"], "invalid_questionnaire")
                self.assertFalse(response.data["persistence_confirmed"])

        self.assertEqual(IssueReport.objects.count(), 0)

    def test_outcomes_preserve_snapshot_and_respect_assistance_history(self):
        self._activate_references()
        report = self._created_report()
        snapshot = deepcopy(report.diagnostic_snapshot)
        fingerprint = report.submission_fingerprint
        url = self._outcome_url(report)

        response = self.client.patch(url, {"outcome": "unresolved"}, format="json")
        self.assertEqual(response.status_code, 200, response.data)
        report.refresh_from_db()
        self.assertEqual(report.diagnostic_snapshot, snapshot)

        assistance = self._make_assistance_request(report)
        response = self.client.patch(url, {"outcome": "resolved"}, format="json")
        self.assertEqual(response.status_code, 409, response.data)
        report.refresh_from_db()
        self.assertEqual(report.troubleshooting_status, "unresolved")
        self.assertFalse(report.is_resolved)

        # The unchanged outcome is still a harmless no-op.
        response = self.client.patch(url, {"outcome": "unresolved"}, format="json")
        self.assertEqual(response.status_code, 200)

        assistance.status = ServiceRequest.Status.CANCELLED
        assistance.cancelled_at = timezone.now()
        assistance.save(
            update_fields=[
                "status",
                "cancelled_at",
                "updated_at",
            ]
        )

        response = self.client.patch(url, {"outcome": "resolved"}, format="json")
        self.assertEqual(response.status_code, 200, response.data)
        report.refresh_from_db()
        self.assertTrue(report.is_resolved)
        self.assertEqual(report.diagnostic_snapshot, snapshot)
        self.assertEqual(report.submission_fingerprint, fingerprint)

    def test_legacy_general_keyword_rule_and_outcome_remain_compatible(self):
        rule = TroubleshootingRule.objects.create(
            issue_category=self.legacy_category,
            fault_area=None,
            symptom_keywords="clicking",
            condition_text="Previously reported clicking.",
            guidance="Obtain qualified starting-system assistance.",
            safety_warning="Do not restart to test the symptom.",
            severity_level="medium",
            requires_assistance=False,
            priority=1,
            is_active=True,
        )

        response = self.client.post(
            self.legacy_url,
            {
                "vehicle_id": self.vehicle.pk,
                "issue_category_id": self.legacy_category.pk,
                "description": "Previously heard clicking.",
            },
            format="json",
        )
        self.assertEqual(response.status_code, 201, response.data)
        report = IssueReport.objects.get()
        self.assertEqual(report.matched_rule_id, rule.pk)
        self.assertEqual(report.recommended_action, rule.guidance)
        self.assertIsNone(report.submission_id)
        self.assertIsNone(report.diagnostic_snapshot)
        self.assertFalse(response.data["issue_report"]["requires_assistance"])

        # Preserve the existing live-rule behavior for unsnapshotted legacy data.
        rule.requires_assistance = True
        rule.save(update_fields=["requires_assistance"])
        response = self.client.get(self._detail_url(report))
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.data["requires_assistance"])

        response = self.client.patch(
            self._outcome_url(report),
            {"outcome": "resolved"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        report.refresh_from_db()
        self.assertTrue(report.is_resolved)
        self.assertIsNone(report.diagnostic_snapshot)

    def test_canonical_category_cannot_use_legacy_keyword_endpoint(self):
        self._activate_references()

        with patch("diagnostics.views.find_troubleshooting_rule") as matcher:
            response = self.client.post(
                self.legacy_url,
                {
                    "vehicle_id": self.vehicle.pk,
                    "issue_category_id": (self.categories["starting_battery"].pk),
                    "description": "Previously heard clicking.",
                },
                format="json",
            )
            matcher.assert_not_called()

        self.assertEqual(response.status_code, 400)
        self.assertIn("issue_category_id", response.data)
        self.assertEqual(IssueReport.objects.count(), 0)

    def test_mapping_failure_retains_computed_emergency_guidance(self):
        self._activate_references()
        FaultArea.objects.filter(
            issue_category__code="brakes_steering",
            code="braking_system",
        ).update(is_active=False)

        response = self._post(self._payload(answers={"braking_loss": "yes"}))
        self.assertEqual(response.status_code, 503, response.data)
        self.assertEqual(response.data["code"], "reference_unavailable")
        self.assertFalse(response.data["persistence_confirmed"])
        guidance = response.data["preliminary_guidance"]
        self.assertEqual(guidance["severity_level"], "emergency")
        self.assertTrue(guidance["recommended_action"])
        self.assertFalse(guidance["driving_safety_confirmed"])
        self.assertEqual(IssueReport.objects.count(), 0)
        self.assertEqual(ServiceRequest.objects.count(), 0)

    def test_database_enforces_submission_uniqueness_and_allows_legacy_nulls(self):
        self._activate_references()
        report = self._created_report()

        # Real database violation, contained in a savepoint so the test's
        # outer transaction remains usable afterward.
        with self.assertRaises(IntegrityError):
            with transaction.atomic():
                IssueReport.objects.create(
                    driver=self.driver,
                    vehicle=self.vehicle,
                    issue_category=report.issue_category,
                    description="Duplicate submission fixture",
                    submission_id=report.submission_id,
                )

        self.assertEqual(IssueReport.objects.count(), 1)

        for index in range(2):
            IssueReport.objects.create(
                driver=self.driver,
                vehicle=self.vehicle,
                issue_category=self.legacy_category,
                description=f"Legacy fixture {index}",
                submission_id=None,
            )

        self.assertEqual(
            IssueReport.objects.filter(submission_id__isnull=True).count(),
            2,
        )

    def test_duplicate_insert_recovery_returns_existing_winner(self):
        # The database-enforced uniqueness and replay recovery must work
        # on both SQLite and PostgreSQL.
        self._activate_references()
        winner = self._created_report()
        original_lookup = services._existing_submission_result
        calls = 0

        def temporarily_hide_winner(*args, **kwargs):
            nonlocal calls
            calls += 1
            if calls <= 2:
                return None
            return original_lookup(*args, **kwargs)

        # Simulate two prechecks missing a concurrent winner. The attempted
        # duplicate INSERT and its UNIQUE violation are real database work.
        with patch(
            "diagnostics.services._existing_submission_result",
            side_effect=temporarily_hide_winner,
        ) as lookup:
            response = self._post()

        self.assertEqual(lookup.call_count, 3)
        self.assertEqual(response.status_code, 200, response.data)
        self.assertTrue(response.data["replayed"])
        self.assertEqual(response.data["issue_report_id"], winner.pk)
        self.assertEqual(IssueReport.objects.count(), 1)
        self._assert_private(response, winner.submission_fingerprint)

    def test_sqlite_lock_failures_are_sanitized_and_not_retried(self):
        if connection.vendor != "sqlite":
            self.skipTest("SQLite-specific native lock error codes")
        self._activate_references()
        payload = self._payload(answers={"braking_loss": "yes"})
        marker = "private-database-error-marker"

        for native_code in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
            with self.subTest(native_code=native_code):
                native = sqlite3.OperationalError(marker)
                native.sqlite_errorcode = native_code
                error = OperationalError(marker)
                error.__cause__ = native

                with patch(
                    "diagnostics.services.IssueReport.save",
                    side_effect=error,
                ) as save:
                    response = self._post(payload)
                    save.assert_called_once()

                self.assertEqual(response.status_code, 503, response.data)
                self.assertEqual(response.data["code"], "diagnostics_busy")
                self.assertFalse(response.data["persistence_confirmed"])
                self.assertEqual(
                    response.data["preliminary_guidance"]["severity_level"],
                    "emergency",
                )
                self.assertNotIn(marker, response.content.decode())
                self.assertEqual(IssueReport.objects.count(), 0)
                self.assertEqual(ServiceRequest.objects.count(), 0)

        # A separate explicit request with the same UUID remains possible.
        response = self._post(payload)
        self.assertEqual(response.status_code, 201, response.data)
        self.assertEqual(IssueReport.objects.count(), 1)

    def test_response_read_failure_does_not_claim_report_was_unsaved(self):
        self._activate_references()
        marker = "private-response-read-error"

        with patch(
            "diagnostics.views.IssueReportSerializer.data",
            new_callable=PropertyMock,
            side_effect=DatabaseError(marker),
        ):
            response = self._post()

        self.assertEqual(response.status_code, 503, response.data)
        self.assertEqual(response.data["code"], "saved_report_response_unavailable")
        self.assertTrue(response.data["persistence_confirmed"])
        report = IssueReport.objects.get()
        self.assertEqual(response.data["issue_report_id"], report.pk)
        self.assertNotIn(marker, response.content.decode())
        self._assert_private(response, report.submission_fingerprint)

        with patch("diagnostics.services.evaluate_questionnaire") as evaluate:
            response = self._post()
            evaluate.assert_not_called()

        self.assertEqual(response.status_code, 200, response.data)
        self.assertTrue(response.data["replayed"])
        self.assertEqual(IssueReport.objects.count(), 1)
        self.assertEqual(ServiceRequest.objects.count(), 0)
