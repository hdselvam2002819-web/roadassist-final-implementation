from collections.abc import Mapping
from dataclasses import dataclass, replace

from vehicles.models import Vehicle

QUESTIONNAIRE_VERSION = "2"

ANSWER_CHOICES = (
    ("yes", "Yes"),
    ("no", "No"),
    ("unsure", "Not sure"),
)

ANSWER_VALUES = frozenset(value for value, _ in ANSWER_CHOICES)

VEHICLE_TYPES = frozenset(Vehicle.VehicleType.values)
FUEL_TYPES = frozenset(Vehicle.FuelType.values)

COMBUSTION_FUELS = frozenset(
    {
        Vehicle.FuelType.PETROL.value,
        Vehicle.FuelType.DIESEL.value,
        Vehicle.FuelType.HYBRID.value,
    }
)

CONVENTIONAL_STARTING_FUELS = frozenset(
    {
        Vehicle.FuelType.PETROL.value,
        Vehicle.FuelType.DIESEL.value,
    }
)

ELECTRIFIED_FUELS = frozenset(
    {
        Vehicle.FuelType.HYBRID.value,
        Vehicle.FuelType.ELECTRIC.value,
    }
)

KNOWN_ROUTINE_FUELS = FUEL_TYPES - {
    Vehicle.FuelType.OTHER.value,
}

SUPPORTED_ROUTINE_VEHICLE_TYPES = VEHICLE_TYPES - {
    Vehicle.VehicleType.OTHER.value,
}

CATEGORY_LABELS = {
    "starting_battery": "Starting and battery",
    "tyres_wheels": "Tyres and wheels",
    "cooling_overheating": "Cooling and overheating",
    "brakes_steering": "Brakes and steering",
    "engine_running": "Engine warnings and stalling",
    "fuel_electrical": "Fuel and electrical",
}

INTRODUCTION = (
    "Use RoadAssist only when you are stopped somewhere safe. "
    "Answer about this incident using what you have already observed. "
    "Do not restart, drive, dismantle, touch fluids or inspect unsafe "
    "components to obtain an answer. Choose Not sure when uncertain. "
    "If there is immediate danger, prioritize personal safety and "
    "contact local emergency services."
)


class QuestionnaireInputError(ValueError):
    status_code = 400

    def __init__(self, errors):
        self.errors = errors
        super().__init__("Invalid questionnaire submission.")


class QuestionnaireVersionError(QuestionnaireInputError):
    status_code = 409


@dataclass(frozen=True, slots=True)
class Question:
    code: str
    prompt: str
    safety_critical: bool = False
    fuel_types: frozenset[str] = KNOWN_ROUTINE_FUELS

    def to_dict(self):
        return {
            "id": self.code,
            "prompt": self.prompt,
            "safety_critical": self.safety_critical,
            "choices": [
                {"value": value, "label": label} for value, label in ANSWER_CHOICES
            ],
        }


def _question(
    code,
    wording,
    *,
    safety=False,
    fuels=KNOWN_ROUTINE_FUELS,
):
    return Question(
        code=code,
        prompt=f"For this incident, {wording}",
        safety_critical=safety,
        fuel_types=frozenset(fuels),
    )


WEAK_LIGHTS = _question(
    "weak_lights",
    "were the dashboard lights unusually weak or absent during "
    "an earlier attempt to start or make the vehicle ready?",
)

READY_FAILURE = _question(
    "ready_failure",
    "did the vehicle fail to show its usual ready-to-drive indication "
    "during an earlier attempt?",
    fuels=ELECTRIFIED_FUELS,
)

CATEGORY_QUESTIONS = {
    "starting_battery": (
        _question(
            "starting_clicks",
            "did you hear repeated clicking during an earlier " "starting attempt?",
            fuels=CONVENTIONAL_STARTING_FUELS,
        ),
        WEAK_LIGHTS,
        READY_FAILURE,
    ),
    "tyres_wheels": (
        _question(
            "visible_tyre_damage",
            "have you already noticed a flat or visibly damaged tyre?",
        ),
        _question(
            "tyre_pressure_warning",
            "has a tyre-pressure warning appeared? Choose Not sure "
            "if this warning is unavailable or unfamiliar.",
        ),
    ),
    "cooling_overheating": (
        _question(
            "low_coolant_message",
            "has a low-coolant message appeared? Do not check "
            "the coolant or open any cap to answer.",
        ),
        _question(
            "other_cooling_warning",
            "have you already seen a dashboard warning specifically "
            "about the cooling system, other than a low-coolant, "
            "high-temperature, or STOP/do-not-drive warning? "
            "Choose Not sure if you cannot identify the warning.",
        ),
    ),
    "brakes_steering": (
        _question(
            "braking_noise_or_vibration",
            "did you notice unusual braking noise or vibration " "before stopping?",
        ),
        _question(
            "steering_loose_or_vibration",
            "did the steering wheel feel unusually loose or "
            "shake abnormally while driving before you stopped? "
            "Do not drive to check.",
        ),
    ),
    "engine_running": (
        _question(
            "engine_warning_flashing",
            "was the engine warning light flashing while the engine "
            "was running earlier, rather than during its start-up checks?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "rough_running_or_power_loss",
            "was the engine running roughly or losing power " "before you stopped?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "engine_stalled",
            "did the engine stop unexpectedly before you stopped " "the vehicle?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "engine_warning_steady",
            "was the engine warning continuously illuminated while "
            "the engine was running earlier?",
            fuels=COMBUSTION_FUELS,
        ),
    ),
    "fuel_electrical": (
        _question(
            "suspected_wrong_fuel",
            "do you suspect that the wrong fuel was added?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "fuel_near_empty",
            "did the fuel gauge indicate empty or nearly empty " "before the problem?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "stopped_or_failed_start",
            "did the vehicle stop unexpectedly or fail to start "
            "or become ready during an earlier attempt?",
            fuels=COMBUSTION_FUELS,
        ),
        _question(
            "charging_warning",
            "did a battery or electrical charging-system warning "
            "appear while the vehicle was running or ready earlier?",
        ),
        replace(
            READY_FAILURE,
            fuel_types=frozenset({"electric"}),
        ),
        _question(
            "traction_charge_low",
            "did the traction-battery display indicate empty or "
            "very low charge before the problem?",
            fuels={Vehicle.FuelType.ELECTRIC.value},
        ),
        # Used only for the battery-electric energy/readiness branch.
        _question(
            "weak_lights",
            "were the dashboard lights unusually weak or absent "
            "during an earlier attempt to make the vehicle ready?",
            fuels={Vehicle.FuelType.ELECTRIC.value},
        ),
    ),
}


def validate_context(*, category_code, vehicle_type, fuel_type):
    errors = {}

    if not isinstance(category_code, str) or category_code not in CATEGORY_LABELS:
        errors["category_code"] = ["Unsupported problem group."]

    if not isinstance(vehicle_type, str) or vehicle_type not in VEHICLE_TYPES:
        errors["vehicle_type"] = ["Unsupported vehicle type."]

    if not isinstance(fuel_type, str) or fuel_type not in FUEL_TYPES:
        errors["fuel_type"] = ["Unsupported fuel type."]

    if errors:
        raise QuestionnaireInputError(errors)


def _safety_questions(fuel_type):
    stop_wording = (
        "has an explicit STOP or do-not-drive warning appeared? "
        "Do not count ordinary lights shown only during start-up checks."
    )

    if fuel_type in COMBUSTION_FUELS:
        stop_wording = (
            "has an explicit STOP or do-not-drive warning appeared, "
            "or did an oil-pressure warning remain on while the engine "
            "was running earlier? Do not count ordinary lights shown "
            "only before the engine started."
        )

    questions = [
        _question(
            "smoke_or_fire",
            "have you already noticed smoke or flames from this vehicle?",
            safety=True,
            fuels=FUEL_TYPES,
        ),
    ]

    if fuel_type != Vehicle.FuelType.ELECTRIC.value:
        questions.append(
            _question(
                "suspected_fuel_leak",
                "have you already noticed a suspected fuel leak "
                "or strong fuel smell from this vehicle?",
                safety=True,
                fuels=FUEL_TYPES,
            )
        )

    questions.extend(
        [
            _question(
                "braking_loss",
                "have you experienced loss of braking or seriously " "reduced braking?",
                safety=True,
                fuels=FUEL_TYPES,
            ),
            _question(
                "steering_loss",
                "have you experienced loss of steering control or "
                "suddenly very heavy steering?",
                safety=True,
                fuels=FUEL_TYPES,
            ),
            _question(
                "overheating",
                "have you already noticed a high-temperature warning "
                "or steam suggesting overheating?",
                safety=True,
                fuels=FUEL_TYPES,
            ),
            _question(
                "stop_warning",
                stop_wording,
                safety=True,
                fuels=FUEL_TYPES,
            ),
        ]
    )

    if fuel_type in ELECTRIFIED_FUELS:
        questions.append(
            _question(
                "electrical_danger",
                "have you already noticed sparks, dangerous electrical "
                "damage, or suspected traction-battery damage? "
                "Do not approach or inspect wiring or the battery to answer.",
                safety=True,
                fuels=ELECTRIFIED_FUELS,
            )
        )

    return tuple(questions)


def get_questions(*, category_code, vehicle_type, fuel_type):
    validate_context(
        category_code=category_code,
        vehicle_type=vehicle_type,
        fuel_type=fuel_type,
    )

    safety = _safety_questions(fuel_type)

    if vehicle_type not in SUPPORTED_ROUTINE_VEHICLE_TYPES:
        return safety

    routine = tuple(
        question
        for question in CATEGORY_QUESTIONS[category_code]
        if fuel_type in question.fuel_types
    )

    return safety + routine


def build_questionnaire(*, category_code, vehicle_type, fuel_type):
    questions = get_questions(
        category_code=category_code,
        vehicle_type=vehicle_type,
        fuel_type=fuel_type,
    )

    return {
        "questionnaire_version": QUESTIONNAIRE_VERSION,
        "category_code": category_code,
        "category_label": CATEGORY_LABELS[category_code],
        "vehicle_type": vehicle_type,
        "fuel_type": fuel_type,
        "introduction": INTRODUCTION,
        "questions": [question.to_dict() for question in questions],
    }


def validate_answers(answers, questions):
    if not isinstance(answers, Mapping):
        raise QuestionnaireInputError(
            {
                "answers": ["Answers must be an object keyed by question ID."],
            }
        )

    allowed = {question.code for question in questions}
    errors = {}
    cleaned = {}

    for code, value in answers.items():
        if not isinstance(code, str) or code not in allowed:
            errors["answers"] = ["An unknown or inapplicable question was supplied."]
            continue

        if not isinstance(value, str) or value not in ANSWER_VALUES:
            errors[f"answers.{code}"] = ["Use yes, no or unsure."]
            continue

        cleaned[code] = value

    if errors:
        raise QuestionnaireInputError(errors)

    return cleaned
