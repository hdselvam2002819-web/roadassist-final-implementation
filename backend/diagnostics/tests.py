import json
from copy import deepcopy

from django.test import SimpleTestCase

from .questionnaire import (
    CATEGORY_LABELS,
    QUESTIONNAIRE_VERSION,
    QuestionnaireInputError,
    QuestionnaireVersionError,
    build_questionnaire,
    get_questions,
)
from .rule_engine import (
    PRELIMINARY_RESULT,
    ROUTINE_RULES,
    evaluate_questionnaire,
)

# Explicit fixtures: do not derive expected conditions from production rules.
# Each row contains: rule, category, fuel, routine answers, severity.
ROUTINE_CASES = (
    (
        "R01",
        "starting_battery",
        "petrol",
        {"starting_clicks": "yes", "weak_lights": "yes"},
        "medium",
    ),
    (
        "R02",
        "starting_battery",
        "diesel",
        {"starting_clicks": "yes", "weak_lights": "no"},
        "medium",
    ),
    (
        "R03",
        "tyres_wheels",
        "petrol",
        {"visible_tyre_damage": "yes"},
        "high",
    ),
    (
        "R04",
        "tyres_wheels",
        "diesel",
        {"visible_tyre_damage": "no", "tyre_pressure_warning": "yes"},
        "high",
    ),
    (
        "R05",
        "cooling_overheating",
        "electric",
        {"low_coolant_message": "yes"},
        "high",
    ),
    (
        "R06",
        "brakes_steering",
        "hybrid",
        {"braking_noise_or_vibration": "yes"},
        "high",
    ),
    (
        "R07",
        "engine_running",
        "petrol",
        {"engine_warning_flashing": "yes"},
        "high",
    ),
    (
        "R08",
        "engine_running",
        "diesel",
        {
            "engine_warning_steady": "yes",
            "engine_warning_flashing": "no",
            "rough_running_or_power_loss": "no",
            "engine_stalled": "no",
        },
        "medium",
    ),
    (
        "R09",
        "engine_running",
        "hybrid",
        {"engine_stalled": "yes"},
        "high",
    ),
    (
        "R10",
        "fuel_electrical",
        "diesel",
        {"suspected_wrong_fuel": "yes"},
        "high",
    ),
    (
        "R11",
        "fuel_electrical",
        "petrol",
        {
            "fuel_near_empty": "yes",
            "stopped_or_failed_start": "yes",
            "suspected_wrong_fuel": "no",
            "charging_warning": "no",
        },
        "medium",
    ),
    (
        "R12",
        "fuel_electrical",
        "electric",
        {"charging_warning": "yes"},
        "high",
    ),
    (
        "R13",
        "starting_battery",
        "hybrid",
        {"ready_failure": "yes", "weak_lights": "yes"},
        "medium",
    ),
    (
        "R14",
        "fuel_electrical",
        "electric",
        {
            "traction_charge_low": "yes",
            "ready_failure": "yes",
            "weak_lights": "no",
            "charging_warning": "no",
        },
        "medium",
    ),
    (
        "R15",
        "brakes_steering",
        "electric",
        {"braking_noise_or_vibration": "no", "steering_loose_or_vibration": "yes"},
        "high",
    ),
    (
        "R16",
        "brakes_steering",
        "petrol",
        {"braking_noise_or_vibration": "yes", "steering_loose_or_vibration": "yes"},
        "high",
    ),
)


# Policy, triggering answer, effective category, severity.
SAFETY_CASES = (
    ("S01", "smoke_or_fire", "fuel_electrical", "emergency"),
    ("S02", "suspected_fuel_leak", "fuel_electrical", "emergency"),
    ("S03", "braking_loss", "brakes_steering", "emergency"),
    ("S04", "steering_loss", "brakes_steering", "emergency"),
    ("S05", "overheating", "cooling_overheating", "high"),
    ("S06", "stop_warning", "engine_running", "high"),
)


class DiagnosticEngineTests(SimpleTestCase):
    """Pure evaluator tests. Database access is deliberately prohibited."""

    def _safe_answers(self, category, fuel="petrol", vehicle="car"):
        return {
            question.code: "no"
            for question in get_questions(
                category_code=category,
                vehicle_type=vehicle,
                fuel_type=fuel,
            )
            if question.safety_critical
        }

    def _evaluate(
        self,
        category="starting_battery",
        answers=None,
        *,
        fuel="petrol",
        vehicle="car",
        complete_safety=True,
    ):
        supplied = (
            self._safe_answers(category, fuel, vehicle) if complete_safety else {}
        )
        if answers is not None:
            supplied.update(answers)

        return evaluate_questionnaire(
            questionnaire_version=QUESTIONNAIRE_VERSION,
            category_code=category,
            vehicle_type=vehicle,
            fuel_type=fuel,
            answers=supplied,
        )

    def _assert_fallback(self, result, reason):
        self.assertEqual(result.source, "fallback")
        self.assertEqual(result.reason, reason)
        self.assertEqual(result.primary.code, "FALLBACK")
        self.assertEqual(result.primary.severity_level, "high")
        self.assertIsNone(result.primary.fault_area_code)
        self.assertIsNone(result.routine_rule)

        snapshot = result.to_snapshot()
        self.assertTrue(snapshot["requires_assistance"])
        self.assertFalse(snapshot["driving_safety_confirmed"])
        self.assertTrue(
            snapshot["assistance_requirements"]["requires_general_assessment"]
        )

    def test_all_sixteen_routine_outcomes(self):
        expected_codes = {f"R{number:02d}" for number in range(1, 17)}
        self.assertEqual(len(ROUTINE_CASES), 16)
        self.assertEqual({row[0] for row in ROUTINE_CASES}, expected_codes)
        self.assertEqual(
            {rule.decision.code for rule in ROUTINE_RULES},
            expected_codes,
        )
        self.assertEqual(len(ROUTINE_RULES), 16)

        for code, category, fuel, answers, severity in ROUTINE_CASES:
            with self.subTest(rule=code):
                result = self._evaluate(category, answers, fuel=fuel)

                self.assertEqual(result.source, "structured_rule")
                self.assertEqual(result.reason, "deterministic_match")
                self.assertEqual(result.primary.code, code)
                self.assertEqual(result.primary.category_code, category)
                self.assertEqual(result.primary.severity_level, severity)
                if code == "R16":
                    self.assertIsNone(result.primary.fault_area_code)
                else:
                    self.assertIsNotNone(result.primary.fault_area_code)
                self.assertIsNotNone(result.routine_rule)
                self.assertIn(code, result.matched_routine_codes)
                self.assertEqual(result.safety_decisions, ())

                snapshot = result.to_snapshot()
                self.assertEqual(snapshot["matched_routine_definition"]["code"], code)
                self.assertEqual(
                    snapshot["questionnaire_version"], QUESTIONNAIRE_VERSION
                )
                self.assertEqual(snapshot["fuel_type_at_evaluation"], fuel)
                self.assertTrue(snapshot["requires_assistance"])
                self.assertFalse(snapshot["driving_safety_confirmed"])
                self.assertIn(PRELIMINARY_RESULT, snapshot["troubleshooting_result"])
                self.assertTrue(snapshot["recommended_action"])
                self.assertTrue(snapshot["safety_warning"])
                self.assertEqual(
                    snapshot["assistance_requirements"]["requires_general_assessment"],
                    code == "R16",
                )

    def test_all_safety_policies_override_a_matching_routine_rule(self):
        for code, question, category, severity in SAFETY_CASES:
            with self.subTest(policy=code):
                result = self._evaluate(
                    answers={
                        "starting_clicks": "yes",
                        "weak_lights": "yes",
                        question: "yes",
                    },
                )

                self.assertEqual(result.source, "safety_override")
                self.assertEqual(result.primary.code, code)
                self.assertEqual(result.primary.category_code, category)
                self.assertEqual(result.primary.severity_level, severity)
                self.assertIsNone(result.routine_rule)
                self.assertEqual(result.matched_routine_codes, ())

    def test_positive_safety_answer_allows_early_completion(self):
        for code, question, _, _ in SAFETY_CASES:
            with self.subTest(policy=code):
                result = self._evaluate(
                    answers={question: "yes"},
                    complete_safety=False,
                )

                self.assertEqual(result.primary.code, code)
                snapshot = result.to_snapshot()
                self.assertEqual(snapshot["answers"], {question: "yes"})
                recorded = {
                    item["id"]: item["answer"] for item in snapshot["questions"]
                }
                self.assertIsNone(recorded["starting_clicks"])

    def test_electrified_safety_variants_and_combined_warnings(self):
        for fuel in ("hybrid", "electric"):
            with self.subTest(fuel=fuel, policy="S01"):
                result = self._evaluate(
                    answers={"electrical_danger": "yes"},
                    fuel=fuel,
                    complete_safety=False,
                )
                self.assertEqual(result.primary.code, "S01")
                self.assertEqual(result.primary.fault_area_code, "high_voltage_safety")
                self.assertEqual(result.primary.severity_level, "emergency")

            with self.subTest(fuel=fuel, policy="S06"):
                result = self._evaluate(
                    answers={"stop_warning": "yes"},
                    fuel=fuel,
                    complete_safety=False,
                )
                self.assertEqual(result.primary.code, "S06")
                self.assertEqual(result.primary.category_code, "fuel_electrical")

        result = self._evaluate(
            answers={question: "yes" for _, question, _, _ in SAFETY_CASES},
            complete_safety=False,
        )
        self.assertEqual(result.primary.code, "S01")
        self.assertEqual(
            [decision.code for decision in result.safety_decisions],
            [row[0] for row in SAFETY_CASES],
        )
        snapshot = result.to_snapshot()
        for decision in result.safety_decisions:
            self.assertIn(decision.guidance, snapshot["recommended_action"])
        self.assertEqual(len(snapshot["triggered_safety_decisions"]), 6)

    def test_missing_and_uncertain_safety_answers_remain_conservative(self):
        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            safe = self._safe_answers("tyres_wheels", fuel)
            for question in safe:
                with self.subTest(fuel=fuel, question=question, answer="missing"):
                    answers = {**safe, "visible_tyre_damage": "yes"}
                    del answers[question]

                    with self.assertRaises(QuestionnaireInputError) as caught:
                        self._evaluate(
                            "tyres_wheels",
                            answers,
                            fuel=fuel,
                            complete_safety=False,
                        )

                    self.assertEqual(caught.exception.status_code, 400)
                    self.assertEqual(
                        caught.exception.errors["missing_question_ids"],
                        [question],
                    )

                with self.subTest(fuel=fuel, question=question, answer="unsure"):
                    result = self._evaluate(
                        "tyres_wheels",
                        {
                            "visible_tyre_damage": "yes",
                            question: "unsure",
                        },
                        fuel=fuel,
                    )
                    self._assert_fallback(result, "safety_uncertain")

        # A known hazard still escalates despite another uncertain safety answer.
        result = self._evaluate(
            answers={"smoke_or_fire": "yes", "braking_loss": "unsure"},
            complete_safety=False,
        )
        self.assertEqual(result.primary.code, "S01")

    def test_unrelated_missing_or_uncertain_routine_answers_allow_matches(self):
        cases = (
            ("tyres_wheels", {"visible_tyre_damage": "yes"}, "R03"),
            (
                "tyres_wheels",
                {
                    "visible_tyre_damage": "yes",
                    "tyre_pressure_warning": "unsure",
                },
                "R03",
            ),
            (
                "engine_running",
                {
                    "rough_running_or_power_loss": "yes",
                    "engine_warning_flashing": "unsure",
                },
                "R07",
            ),
            (
                "engine_running",
                {"engine_stalled": "yes", "engine_warning_steady": "unsure"},
                "R09",
            ),
            (
                "fuel_electrical",
                {"suspected_wrong_fuel": "yes", "charging_warning": "unsure"},
                "R10",
            ),
        )
        for category, answers, expected in cases:
            with self.subTest(category=category, answers=answers):
                result = self._evaluate(category, answers)
                self.assertEqual(result.source, "structured_rule")
                self.assertEqual(result.primary.code, expected)

    def test_missing_or_unsure_required_conditions_are_not_treated_as_no(self):
        cases = (
            (
                "starting_battery",
                {"starting_clicks": "yes", "weak_lights": "no"},
                "weak_lights",
            ),
            (
                "tyres_wheels",
                {"visible_tyre_damage": "no", "tyre_pressure_warning": "yes"},
                "visible_tyre_damage",
            ),
            (
                "engine_running",
                {
                    "engine_warning_steady": "yes",
                    "engine_warning_flashing": "no",
                    "rough_running_or_power_loss": "no",
                    "engine_stalled": "no",
                },
                "engine_stalled",
            ),
            (
                "fuel_electrical",
                {
                    "fuel_near_empty": "yes",
                    "stopped_or_failed_start": "yes",
                    "suspected_wrong_fuel": "no",
                    "charging_warning": "no",
                },
                "suspected_wrong_fuel",
            ),
        )
        for category, baseline, question in cases:
            for state in ("missing", "unsure"):
                with self.subTest(category=category, question=question, state=state):
                    answers = dict(baseline)
                    if state == "missing":
                        del answers[question]
                    else:
                        answers[question] = "unsure"

                    result = self._evaluate(category, answers)
                    self._assert_fallback(result, "no_structured_match")

    def test_stalling_precedes_overlapping_engine_management_symptoms(self):
        for symptom in (
            "engine_warning_flashing",
            "rough_running_or_power_loss",
        ):
            with self.subTest(symptom=symptom):
                answers = {"engine_stalled": "yes", symptom: "yes"}
                result = self._evaluate("engine_running", answers)

                self.assertEqual(result.primary.code, "R09")
                self.assertEqual(
                    result.primary.fault_area_code, "stalling_running_fault"
                )
                self.assertEqual(result.primary.severity_level, "high")
                self.assertEqual(result.matched_routine_codes, ("R09", "R07"))

                reversed_result = self._evaluate(
                    "engine_running",
                    dict(reversed(list(answers.items()))),
                )

                self.assertEqual(result.to_snapshot(), reversed_result.to_snapshot())

    def test_new_cooling_warning_outcomes_and_unknowns(self):
        cases = (
            ({"other_cooling_warning": "yes"}, "R05"),
            (
                {"low_coolant_message": "yes", "other_cooling_warning": "unsure"},
                "R05",
            ),
            (
                {"low_coolant_message": "no", "other_cooling_warning": "no"},
                "FALLBACK",
            ),
            (
                {"low_coolant_message": "no", "other_cooling_warning": "unsure"},
                "FALLBACK",
            ),
        )
        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            for answers, expected in cases:
                with self.subTest(fuel=fuel, answers=answers):
                    result = self._evaluate("cooling_overheating", answers, fuel=fuel)
                    self.assertEqual(result.primary.code, expected)
                    if expected == "FALLBACK":
                        self._assert_fallback(result, "no_structured_match")
                    else:
                        self.assertEqual(
                            result.primary.fault_area_code, "cooling_system"
                        )
                        self.assertEqual(result.primary.severity_level, "high")

        result = self._evaluate(
            "cooling_overheating",
            {"other_cooling_warning": "yes", "overheating": "yes"},
        )
        self.assertEqual(result.primary.code, "S05")

    def test_brakes_and_steering_combinations_and_safety_priority(self):
        cases = (
            ({"braking_noise_or_vibration": "yes"}, "R06"),
            ({"steering_loose_or_vibration": "yes"}, "R15"),
            (
                {
                    "braking_noise_or_vibration": "unsure",
                    "steering_loose_or_vibration": "yes",
                },
                "R15",
            ),
            (
                {
                    "braking_noise_or_vibration": "yes",
                    "steering_loose_or_vibration": "unsure",
                },
                "R06",
            ),
            (
                {
                    "braking_noise_or_vibration": "yes",
                    "steering_loose_or_vibration": "yes",
                },
                "R16",
            ),
            (
                {
                    "braking_noise_or_vibration": "no",
                    "steering_loose_or_vibration": "no",
                },
                "FALLBACK",
            ),
        )
        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            for answers, code in cases:
                with self.subTest(fuel=fuel, answers=answers):
                    result = self._evaluate("brakes_steering", answers, fuel=fuel)
                    self.assertEqual(result.primary.code, code)
                    if code == "R16":
                        self.assertEqual(
                            result.matched_routine_codes, ("R16", "R06", "R15")
                        )
                        self.assertIsNone(result.primary.fault_area_code)
                        snapshot = result.to_snapshot()
                        self.assertTrue(
                            snapshot["assistance_requirements"][
                                "requires_general_assessment"
                            ]
                        )
                        reversed_result = self._evaluate(
                            "brakes_steering",
                            dict(reversed(list(answers.items()))),
                            fuel=fuel,
                        )
                        self.assertEqual(snapshot, reversed_result.to_snapshot())
                    elif code == "FALLBACK":
                        self._assert_fallback(result, "no_structured_match")

        for hazard, code in (("braking_loss", "S03"), ("steering_loss", "S04")):
            with self.subTest(hazard=hazard):
                result = self._evaluate(
                    "brakes_steering",
                    {
                        "braking_noise_or_vibration": "yes",
                        "steering_loose_or_vibration": "yes",
                        hazard: "yes",
                    },
                )
                self.assertEqual(result.primary.code, code)
                self.assertEqual(result.primary.severity_level, "emergency")

    def test_fuel_question_applicability_and_starting_outcomes(self):
        base_safety = {
            "smoke_or_fire",
            "suspected_fuel_leak",
            "braking_loss",
            "steering_loss",
            "overheating",
            "stop_warning",
        }
        combustion_fuel_questions = {
            "suspected_wrong_fuel",
            "fuel_near_empty",
            "stopped_or_failed_start",
            "charging_warning",
        }
        engine_questions = {
            "engine_warning_flashing",
            "rough_running_or_power_loss",
            "engine_stalled",
            "engine_warning_steady",
        }

        for fuel in ("petrol", "diesel", "hybrid", "electric"):
            with self.subTest(fuel=fuel):
                electrified = fuel in {"hybrid", "electric"}
                expected_safety = set(base_safety)
                if electrified:
                    expected_safety.add("electrical_danger")
                if fuel == "electric":
                    expected_safety.remove("suspected_fuel_leak")

                expected_start = (
                    {"weak_lights", "ready_failure"}
                    if electrified
                    else {"weak_lights", "starting_clicks"}
                )
                expected_fuel = (
                    {
                        "charging_warning",
                        "ready_failure",
                        "traction_charge_low",
                        "weak_lights",
                    }
                    if fuel == "electric"
                    else combustion_fuel_questions
                )

                for category, expected_routine in (
                    ("starting_battery", expected_start),
                    ("fuel_electrical", expected_fuel),
                    (
                        "cooling_overheating",
                        {"low_coolant_message", "other_cooling_warning"},
                    ),
                    (
                        "brakes_steering",
                        {"braking_noise_or_vibration", "steering_loose_or_vibration"},
                    ),
                    (
                        "engine_running",
                        set() if fuel == "electric" else engine_questions,
                    ),
                ):
                    questionnaire = build_questionnaire(
                        category_code=category,
                        vehicle_type="car",
                        fuel_type=fuel,
                    )
                    questions = questionnaire["questions"]
                    ids = [item["id"] for item in questions]
                    self.assertEqual(len(ids), len(set(ids)))
                    self.assertEqual(
                        {item["id"] for item in questions if item["safety_critical"]},
                        expected_safety,
                    )
                    self.assertEqual(
                        {
                            item["id"]
                            for item in questions
                            if not item["safety_critical"]
                        },
                        expected_routine,
                    )
                    for item in questions:
                        self.assertTrue(item["prompt"].startswith("For this incident,"))
                        self.assertEqual(
                            [choice["value"] for choice in item["choices"]],
                            ["yes", "no", "unsure"],
                        )

                answers = {"weak_lights": "yes"}
                answers["ready_failure" if electrified else "starting_clicks"] = "yes"
                result = self._evaluate(answers=answers, fuel=fuel)
                self.assertEqual(result.primary.code, "R13" if electrified else "R01")

    def test_vehicle_applicability_and_conservative_no_match(self):
        for vehicle in ("car", "motorcycle", "van", "suv", "truck"):
            with self.subTest(vehicle=vehicle):
                result = self._evaluate(
                    "tyres_wheels",
                    {"visible_tyre_damage": "yes"},
                    vehicle=vehicle,
                )
                self.assertEqual(result.primary.code, "R03")

        for vehicle, fuel in (("other", "petrol"), ("car", "other")):
            with self.subTest(vehicle=vehicle, fuel=fuel):
                result = self._evaluate(vehicle=vehicle, fuel=fuel)
                self._assert_fallback(result, "unsupported_routine_applicability")

        result = self._evaluate("engine_running", fuel="electric")
        self._assert_fallback(result, "no_applicable_routine_questions")

        for category in CATEGORY_LABELS:
            with self.subTest(category=category, routine_answers="omitted"):
                self._assert_fallback(
                    self._evaluate(category),
                    "no_structured_match",
                )

            with self.subTest(category=category, routine_answers="all_no"):
                answers = {
                    question.code: "no"
                    for question in get_questions(
                        category_code=category,
                        vehicle_type="car",
                        fuel_type="petrol",
                    )
                }
                self._assert_fallback(
                    self._evaluate(category, answers),
                    "no_structured_match",
                )

    def test_invalid_versions_and_answer_values_are_rejected(self):
        for version in ("", "0", "1", "3", None, 1, 2):
            with self.subTest(version=version):
                with self.assertRaises(QuestionnaireVersionError) as caught:
                    evaluate_questionnaire(
                        questionnaire_version=version,
                        category_code="starting_battery",
                        vehicle_type="car",
                        fuel_type="petrol",
                        answers={},
                    )
                self.assertEqual(caught.exception.status_code, 409)
                self.assertIn("questionnaire_version", caught.exception.errors)

        for value in ("YES", "maybe", "", " yes ", True, False, 1, None, [], {}):
            with self.subTest(answer=value):
                with self.assertRaises(QuestionnaireInputError) as caught:
                    self._evaluate(answers={"weak_lights": value})
                self.assertEqual(caught.exception.status_code, 400)
                self.assertIn("answers.weak_lights", caught.exception.errors)

    def test_invalid_payloads_and_inapplicable_questions_are_rejected(self):
        for payload in (None, [], "yes", 1):
            with self.subTest(payload=payload):
                with self.assertRaises(QuestionnaireInputError) as caught:
                    evaluate_questionnaire(
                        questionnaire_version=QUESTIONNAIRE_VERSION,
                        category_code="starting_battery",
                        vehicle_type="car",
                        fuel_type="petrol",
                        answers=payload,
                    )
                self.assertIn("answers", caught.exception.errors)

        cases = (
            ("starting_battery", "electric", "starting_clicks"),
            ("starting_battery", "petrol", "ready_failure"),
            ("fuel_electrical", "hybrid", "ready_failure"),
            ("fuel_electrical", "electric", "fuel_near_empty"),
            ("starting_battery", "petrol", "unknown_question"),
        )
        for category, fuel, question in cases:
            with self.subTest(category=category, fuel=fuel, question=question):
                with self.assertRaises(QuestionnaireInputError) as caught:
                    self._evaluate(category, {question: "yes"}, fuel=fuel)
                self.assertIn("answers", caught.exception.errors)

    def test_snapshots_are_serializable_independent_and_do_not_mutate_input(self):
        answers = {"starting_clicks": "yes", "weak_lights": "yes"}
        original = deepcopy(answers)

        result = self._evaluate(answers=answers)
        self.assertEqual(answers, original)

        snapshot = result.to_snapshot()
        pristine = deepcopy(snapshot)
        self.assertEqual(json.loads(json.dumps(snapshot)), snapshot)

        snapshot["answers"]["weak_lights"] = "no"
        snapshot["questions"][0]["prompt"] = "Changed outside the evaluator"
        snapshot["matched_routine_definition"]["all_of"]["weak_lights"] = "no"
        snapshot["assistance_requirements"]["fuel_type"] = "other"

        self.assertEqual(result.to_snapshot(), pristine)
        self.assertEqual(answers, original)
