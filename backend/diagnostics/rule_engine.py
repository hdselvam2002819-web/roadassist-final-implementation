from dataclasses import dataclass

from .models import SeverityLevel
from .questionnaire import (
    COMBUSTION_FUELS,
    CONVENTIONAL_STARTING_FUELS,
    ELECTRIFIED_FUELS,
    KNOWN_ROUTINE_FUELS,
    QUESTIONNAIRE_VERSION,
    SUPPORTED_ROUTINE_VEHICLE_TYPES,
    Question,
    QuestionnaireInputError,
    QuestionnaireVersionError,
    get_questions,
    validate_answers,
)

PRELIMINARY_RESULT = (
    "This is preliminary rule-based guidance, not a confirmed "
    "mechanical diagnosis or a declaration that driving is safe."
)

COMMON_WARNING = (
    "Do not restart, drive, dismantle, touch fluids or inspect unsafe "
    "components to test this guidance. Obtain qualified assistance."
)

SEVERITY_RANK = {
    SeverityLevel.LOW: 0,
    SeverityLevel.MEDIUM: 1,
    SeverityLevel.HIGH: 2,
    SeverityLevel.EMERGENCY: 3,
}


@dataclass(frozen=True, slots=True)
class Decision:
    code: str
    category_code: str
    fault_area_code: str | None
    severity_level: str
    outcome: str
    guidance: str

    def to_dict(self):
        return {
            "code": self.code,
            "category_code": self.category_code,
            "fault_area_code": self.fault_area_code,
            "severity_level": self.severity_level,
            "outcome": self.outcome,
            "guidance": self.guidance,
        }


@dataclass(frozen=True, slots=True)
class RoutineRule:
    decision: Decision
    fuel_types: frozenset[str]
    all_of: tuple[tuple[str, str], ...]
    any_of: tuple[tuple[str, str], ...] = ()
    priority: int = 100

    def matches(self, answers, fuel_type):
        if fuel_type not in self.fuel_types:
            return False

        all_match = all(answers.get(code) == expected for code, expected in self.all_of)

        any_match = not self.any_of or any(
            answers.get(code) == expected for code, expected in self.any_of
        )

        return all_match and any_match

    def to_dict(self):
        return {
            **self.decision.to_dict(),
            "fuel_types": sorted(self.fuel_types),
            "all_of": dict(self.all_of),
            "any_of": dict(self.any_of),
            "priority": self.priority,
        }


def _rule(
    number,
    category,
    fault,
    severity,
    fuels,
    conditions,
    outcome,
    guidance,
    *,
    any_of=(),
):
    return RoutineRule(
        decision=Decision(
            code=f"R{number:02d}",
            category_code=category,
            fault_area_code=fault,
            severity_level=severity,
            outcome=outcome,
            guidance=guidance,
        ),
        fuel_types=frozenset(fuels),
        all_of=tuple(conditions),
        any_of=tuple(any_of),
        priority=number,
    )


ROUTINE_RULES = (
    _rule(
        1,
        "starting_battery",
        "low_voltage_starting",
        SeverityLevel.MEDIUM,
        CONVENTIONAL_STARTING_FUELS,
        (("starting_clicks", "yes"), ("weak_lights", "yes")),
        "Possible low-voltage supply or starting-system problem.",
        "Avoid repeated starting attempts. Request qualified electrical "
        "starting-system assessment. No jump-start procedure is provided.",
    ),
    _rule(
        2,
        "starting_battery",
        "starter_circuit",
        SeverityLevel.MEDIUM,
        CONVENTIONAL_STARTING_FUELS,
        (("starting_clicks", "yes"), ("weak_lights", "no")),
        "Possible starter or starting-circuit problem.",
        "Do not dismantle or repeatedly operate the starter. "
        "Arrange qualified starting-system assessment.",
    ),
    _rule(
        3,
        "tyres_wheels",
        "tyre_damage",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (("visible_tyre_damage", "yes"),),
        "Possible puncture or tyre damage.",
        "Do not continue driving or lift the vehicle through these "
        "instructions. Request tyre assistance and recovery assessment.",
    ),
    _rule(
        4,
        "tyres_wheels",
        "tyre_pressure_assessment",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (
            ("visible_tyre_damage", "no"),
            ("tyre_pressure_warning", "yes"),
        ),
        "Possible tyre-pressure loss or monitoring-system issue.",
        "Obtain a qualified tyre assessment. Do not assume the warning "
        "is harmless or reset it as a repair.",
    ),
    _rule(
        5,
        "cooling_overheating",
        "cooling_system",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (),
        "Possible cooling-system issue.",
        "Do not open the cooling system or handle hot fluids. "
        "Arrange cooling-system assessment and recovery if necessary.",
        any_of=(
            ("low_coolant_message", "yes"),
            ("other_cooling_warning", "yes"),
        ),
    ),
    _rule(
        6,
        "brakes_steering",
        "braking_system",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (("braking_noise_or_vibration", "yes"),),
        "Possible braking-system issue without reported control loss.",
        "Do not perform a road test. Arrange professional braking "
        "inspection and recovery assessment.",
    ),
    _rule(
        7,
        "engine_running",
        "engine_management",
        SeverityLevel.HIGH,
        COMBUSTION_FUELS,
        (),
        "Possible engine-management or combustion-running fault.",
        "Do not restart or drive to reproduce the symptom. "
        "Arrange professional assessment and recovery if required.",
        any_of=(
            ("engine_warning_flashing", "yes"),
            ("rough_running_or_power_loss", "yes"),
        ),
    ),
    _rule(
        8,
        "engine_running",
        "engine_management",
        SeverityLevel.MEDIUM,
        COMBUSTION_FUELS,
        (
            ("engine_warning_steady", "yes"),
            ("engine_warning_flashing", "no"),
            ("rough_running_or_power_loss", "no"),
            ("engine_stalled", "no"),
        ),
        "An engine warning requires inspection; its cause is unknown.",
        "Consult the vehicle-specific instructions and arrange qualified "
        "assessment. This result does not confirm that driving is safe.",
    ),
    _rule(
        9,
        "engine_running",
        "stalling_running_fault",
        SeverityLevel.HIGH,
        COMBUSTION_FUELS,
        (("engine_stalled", "yes"),),
        "Unexplained engine stalling.",
        "Avoid repeated restart attempts. Arrange professional "
        "assessment and recovery.",
    ),
    _rule(
        10,
        "fuel_electrical",
        "fuel_contamination",
        SeverityLevel.HIGH,
        COMBUSTION_FUELS,
        (("suspected_wrong_fuel", "yes"),),
        "Possible fuel contamination or misfuelling.",
        "Do not start or restart the vehicle. Request fuel-system "
        "specialist advice and appropriate recovery.",
    ),
    _rule(
        11,
        "fuel_electrical",
        "fuel_supply",
        SeverityLevel.MEDIUM,
        COMBUSTION_FUELS,
        (
            ("fuel_near_empty", "yes"),
            ("stopped_or_failed_start", "yes"),
            ("suspected_wrong_fuel", "no"),
            ("charging_warning", "no"),
        ),
        "Low fuel may have contributed, but this is not confirmed.",
        "Request fuel-supply assessment or recovery. Do not siphon, "
        "drain fuel or attempt a repair using these instructions.",
    ),
    _rule(
        12,
        "fuel_electrical",
        "charging_system",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (("charging_warning", "yes"),),
        "Possible electrical charging-system problem.",
        "Arrange qualified electrical assessment. Do not assume this "
        "is a confirmed battery fault or apply a generic jump-start procedure.",
    ),
    _rule(
        13,
        "starting_battery",
        "electrified_readiness",
        SeverityLevel.MEDIUM,
        ELECTRIFIED_FUELS,
        (("ready_failure", "yes"), ("weak_lights", "yes")),
        "Possible low-voltage or electrified readiness-system problem.",
        "Request EV/hybrid-appropriate assessment. Do not disconnect "
        "batteries, inspect high-voltage systems or use generic jump-start advice.",
    ),
    _rule(
        14,
        "fuel_electrical",
        "ev_energy_readiness",
        SeverityLevel.MEDIUM,
        {"electric"},
        (
            ("traction_charge_low", "yes"),
            ("ready_failure", "yes"),
            ("weak_lights", "no"),
            ("charging_warning", "no"),
        ),
        "Possible traction-energy depletion or readiness issue.",
        "Arrange EV-appropriate energy assistance or recovery. "
        "Mobile charging availability is not guaranteed.",
    ),
    _rule(
        15,
        "brakes_steering",
        "steering_system",
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (("steering_loose_or_vibration", "yes"),),
        "Possible steering-system issue.",
        "Do not drive to reproduce the symptom. "
        "Arrange qualified steering assessment and recovery evaluation.",
    ),
    _rule(
        16,
        "brakes_steering",
        None,
        SeverityLevel.HIGH,
        KNOWN_ROUTINE_FUELS,
        (
            ("braking_noise_or_vibration", "yes"),
            ("steering_loose_or_vibration", "yes"),
        ),
        "Possible concurrent braking and steering-system concerns.",
        "Do not drive or test either symptom. Arrange qualified "
        "assessment covering both braking and steering, with "
        "appropriate recovery assistance.",
    ),
)


def _safety_decisions(answers, fuel_type):
    decisions = []

    if (
        answers.get("smoke_or_fire") == "yes"
        or answers.get("electrical_danger") == "yes"
    ):
        electrical = answers.get("electrical_danger") == "yes"
        decisions.append(
            Decision(
                code="S01",
                category_code="fuel_electrical",
                fault_area_code=("high_voltage_safety" if electrical else "fire_risk"),
                severity_level=SeverityLevel.EMERGENCY,
                outcome="Possible fire or dangerous electrical hazard.",
                guidance=(
                    "Prioritize personal safety and move away from the hazard "
                    "and traffic when safe. Do not open the bonnet, touch wiring, "
                    "approach a damaged traction battery or attempt firefighting. "
                    "Contact local emergency services if there is immediate danger."
                ),
            )
        )

    if answers.get("suspected_fuel_leak") == "yes":
        decisions.append(
            Decision(
                code="S02",
                category_code="fuel_electrical",
                fault_area_code="fuel_leak",
                severity_level=SeverityLevel.EMERGENCY,
                outcome="Possible fuel hazard.",
                guidance=(
                    "Do not restart or investigate the suspected leak. "
                    "Avoid ignition sources and obtain appropriate help. "
                    "Contact local emergency services if there is immediate danger."
                ),
            )
        )

    if answers.get("braking_loss") == "yes":
        decisions.append(
            Decision(
                code="S03",
                category_code="brakes_steering",
                fault_area_code="braking_system",
                severity_level=SeverityLevel.EMERGENCY,
                outcome="Possible serious braking fault.",
                guidance=(
                    "Do not drive or test the brakes. Arrange qualified "
                    "braking assistance and recovery. Contact emergency "
                    "services if the situation presents immediate danger."
                ),
            )
        )

    if answers.get("steering_loss") == "yes":
        decisions.append(
            Decision(
                code="S04",
                category_code="brakes_steering",
                fault_area_code="steering_system",
                severity_level=SeverityLevel.EMERGENCY,
                outcome="Possible serious steering fault.",
                guidance=(
                    "Do not drive or reproduce the steering symptom. "
                    "Arrange qualified steering assistance and recovery. "
                    "Contact emergency services if there is immediate danger."
                ),
            )
        )

    if answers.get("overheating") == "yes":
        decisions.append(
            Decision(
                code="S05",
                category_code="cooling_overheating",
                fault_area_code="cooling_system",
                severity_level=SeverityLevel.HIGH,
                outcome="Possible overheating or thermal-system problem.",
                guidance=(
                    "Do not continue driving or restart to test. "
                    "Do not open a steaming bonnet, hot cooling system "
                    "or coolant cap. Arrange qualified assessment and recovery."
                ),
            )
        )

    if answers.get("stop_warning") == "yes":
        electrified = fuel_type in ELECTRIFIED_FUELS
        decisions.append(
            Decision(
                code="S06",
                category_code=("fuel_electrical" if electrified else "engine_running"),
                fault_area_code="serious_system_warning",
                severity_level=SeverityLevel.HIGH,
                outcome="A serious vehicle warning requires assessment.",
                guidance=(
                    "Do not restart or drive to test the warning. "
                    "Arrange qualified vehicle-specific assessment "
                    "and recovery if required."
                ),
            )
        )

    return tuple(
        sorted(
            decisions,
            key=lambda decision: (
                -SEVERITY_RANK[decision.severity_level],
                decision.code,
            ),
        )
    )


@dataclass(frozen=True, slots=True)
class Assessment:
    category_requested: str
    vehicle_type: str
    fuel_type: str
    questions: tuple[Question, ...]
    answers: tuple[tuple[str, str], ...]
    source: str
    reason: str
    primary: Decision
    safety_decisions: tuple[Decision, ...] = ()
    routine_rule: RoutineRule | None = None
    matched_routine_codes: tuple[str, ...] = ()

    def to_snapshot(self):
        answer_map = dict(self.answers)
        decisions = self.safety_decisions or (self.primary,)

        # Retain all applicable safety advice, not only the winning category.
        guidance = "\n\n".join(
            dict.fromkeys(decision.guidance for decision in decisions)
        )

        return {
            "questionnaire_version": QUESTIONNAIRE_VERSION,
            "evaluation_source": self.source,
            "evaluation_reason": self.reason,
            "reported_category_code": self.category_requested,
            "effective_category_code": self.primary.category_code,
            "category_reclassified": (
                self.category_requested != self.primary.category_code
            ),
            "vehicle_type_at_evaluation": self.vehicle_type,
            "fuel_type_at_evaluation": self.fuel_type,
            "answers": answer_map,
            "questions": [
                {
                    **question.to_dict(),
                    "answer": answer_map.get(question.code),
                }
                for question in self.questions
            ],
            "primary_decision": self.primary.to_dict(),
            "triggered_safety_decisions": [
                decision.to_dict() for decision in self.safety_decisions
            ],
            "matched_routine_codes": list(self.matched_routine_codes),
            "matched_routine_definition": (
                self.routine_rule.to_dict() if self.routine_rule is not None else None
            ),
            "troubleshooting_result": (f"{self.primary.outcome} {PRELIMINARY_RESULT}"),
            "recommended_action": guidance,
            "safety_warning": COMMON_WARNING,
            "severity_level": self.primary.severity_level,
            "requires_assistance": True,
            "driving_safety_confirmed": False,
            "assistance_requirements": {
                "issue_category_code": self.primary.category_code,
                "fault_area_code": self.primary.fault_area_code,
                "vehicle_type": self.vehicle_type,
                "fuel_type": self.fuel_type,
                "minimum_urgency": self.primary.severity_level,
                "requires_general_assessment": (self.primary.fault_area_code is None),
                "recovery_assessment_required": (
                    self.primary.severity_level
                    in {SeverityLevel.HIGH, SeverityLevel.EMERGENCY}
                ),
                "fuel_specialist_confirmation_required": (
                    self.fuel_type in ELECTRIFIED_FUELS
                ),
                # Metadata only: this batch does not modify matching.
                "eligibility_enforcement_pending": True,
            },
        }


def evaluate_questionnaire(
    *,
    questionnaire_version,
    category_code,
    vehicle_type,
    fuel_type,
    answers,
):
    """
    Evaluate validated-value context without database access or persistence.

    The future API must obtain vehicle_type/fuel_type from the authenticated
    Driver's owned, active Vehicle, not trust client-supplied context.

    Idempotent replay lookup must happen BEFORE calling this evaluator.
    A replay returns its saved snapshot instead of re-evaluating.
    """
    if questionnaire_version != QUESTIONNAIRE_VERSION:
        raise QuestionnaireVersionError(
            {
                "questionnaire_version": [
                    "The questionnaire changed. Reload it before a new submission."
                ],
            }
        )

    questions = get_questions(
        category_code=category_code,
        vehicle_type=vehicle_type,
        fuel_type=fuel_type,
    )
    cleaned = validate_answers(answers, questions)
    answer_items = tuple(
        (question.code, cleaned[question.code])
        for question in questions
        if question.code in cleaned
    )

    def assessment(source, reason, primary, **extra):
        return Assessment(
            category_requested=category_code,
            vehicle_type=vehicle_type,
            fuel_type=fuel_type,
            questions=questions,
            answers=answer_items,
            source=source,
            reason=reason,
            primary=primary,
            **extra,
        )

    def fallback(reason):
        return assessment(
            "fallback",
            reason,
            Decision(
                code="FALLBACK",
                category_code=category_code,
                fault_area_code=None,
                severity_level=SeverityLevel.HIGH,
                outcome="The problem could not be classified safely.",
                guidance=(
                    "Stop troubleshooting if it may be unsafe. "
                    "Arrange qualified assessment and recovery if needed. "
                    "No mechanical diagnosis or permission to drive is given."
                ),
            ),
        )

    safety = _safety_decisions(cleaned, fuel_type)

    if safety:
        # Explicit positive safety answers permit early completion.
        # Missing answers remain missing in the snapshot.
        return assessment(
            "safety_override",
            "reported_safety_condition",
            safety[0],
            safety_decisions=safety,
        )

    safety_questions = tuple(
        question for question in questions if question.safety_critical
    )
    missing_safety = [
        question.code for question in safety_questions if question.code not in cleaned
    ]

    if missing_safety:
        raise QuestionnaireInputError(
            {
                "answers": [
                    "Complete the applicable safety questions.",
                ],
                "missing_question_ids": missing_safety,
            }
        )

    if any(cleaned[question.code] == "unsure" for question in safety_questions):
        return fallback("safety_uncertain")

    if (
        vehicle_type not in SUPPORTED_ROUTINE_VEHICLE_TYPES
        or fuel_type not in KNOWN_ROUTINE_FUELS
    ):
        return fallback("unsupported_routine_applicability")

    routine_questions = tuple(
        question for question in questions if not question.safety_critical
    )

    if not routine_questions:
        return fallback("no_applicable_routine_questions")

    # Routine answers may be incomplete or uncertain.
    # Only explicitly established conditions can match a rule.
    # Missing or unsure answers never satisfy yes/no conditions.
    # Unrelated uncertainty does not invalidate a valid match.

    matches = [
        rule
        for rule in ROUTINE_RULES
        if rule.decision.category_code == category_code
        and rule.matches(cleaned, fuel_type)
    ]

    if not matches:
        return fallback("no_structured_match")

    matches.sort(
        key=lambda rule: (
            -SEVERITY_RANK[rule.decision.severity_level],
            0 if rule.decision.code in {"R09", "R16"} else 1,
            rule.priority,
            rule.decision.code,
        )
    )

    selected = matches[0]

    return assessment(
        "structured_rule",
        "deterministic_match",
        selected.decision,
        routine_rule=selected,
        matched_routine_codes=tuple(rule.decision.code for rule in matches),
    )
