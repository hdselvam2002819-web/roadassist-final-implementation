"""A small reviewed catalogue for prototype make-aware garage matching.

Neither a user's free-text make nor a Provider declaration is rewritten for
presentation. Matching uses explicit canonical keys and never guesses aliases.
"""

import unicodedata

MAKE_CHOICES = (
    ("audi", "Audi"),
    ("bajaj", "Bajaj"),
    ("bmw", "BMW"),
    ("byd", "BYD"),
    ("chery", "Chery"),
    ("chevrolet", "Chevrolet"),
    ("citroen", "Citroën"),
    ("daihatsu", "Daihatsu"),
    ("datsun", "Datsun"),
    ("dfsk", "DFSK"),
    ("ford", "Ford"),
    ("foton", "Foton"),
    ("hino", "Hino"),
    ("honda", "Honda"),
    ("hyundai", "Hyundai"),
    ("isuzu", "Isuzu"),
    ("jac", "JAC"),
    ("jaguar", "Jaguar"),
    ("jeep", "Jeep"),
    ("kia", "Kia"),
    ("ktm", "KTM"),
    ("land_rover", "Land Rover"),
    ("lexus", "Lexus"),
    ("mahindra", "Mahindra"),
    ("maruti_suzuki", "Maruti Suzuki"),
    ("mazda", "Mazda"),
    ("mercedes_benz", "Mercedes-Benz"),
    ("mg", "MG"),
    ("mini", "MINI"),
    ("mitsubishi", "Mitsubishi"),
    ("nissan", "Nissan"),
    ("opel", "Opel"),
    ("peugeot", "Peugeot"),
    ("perodua", "Perodua"),
    ("porsche", "Porsche"),
    ("proton", "Proton"),
    ("renault", "Renault"),
    ("royal_enfield", "Royal Enfield"),
    ("scania", "Scania"),
    ("skoda", "Škoda"),
    ("subaru", "Subaru"),
    ("suzuki", "Suzuki"),
    ("tata", "Tata"),
    ("tesla", "Tesla"),
    ("toyota", "Toyota"),
    ("tvs", "TVS"),
    ("volkswagen", "Volkswagen"),
    ("volvo", "Volvo"),
    ("yadea", "Yadea"),
    ("yamaha", "Yamaha"),
    ("yutong", "Yutong"),
)


def _comparison_text(value):
    if not isinstance(value, str):
        return None
    return " ".join(unicodedata.normalize("NFKC", value).strip().casefold().split())


_MAKE_KEYS = {}
for _key, _label in MAKE_CHOICES:
    _MAKE_KEYS[_comparison_text(_key)] = _key
    _MAKE_KEYS[_comparison_text(_label)] = _key
# Explicit reviewed spelling alias, not a fuzzy match.
_MAKE_KEYS["skoda"] = "skoda"


def canonical_make(value):
    """Return the recognized manufacturer key or None for unknown makes."""
    return _MAKE_KEYS.get(_comparison_text(value))


def normalize_makes(values):
    if not isinstance(values, list) or len(values) > len(MAKE_CHOICES):
        raise ValueError("Supply a bounded list of supported makes.")
    result = []
    for value in values:
        key = canonical_make(value)
        if key is None:
            raise ValueError("Select only recognized vehicle makes.")
        if key in result:
            raise ValueError("Duplicate supported makes are not allowed.")
        result.append(key)
    return sorted(result)


def supports_vehicle_make(capability, vehicle_make):
    """Fail closed for unknown makes, legacy undeclared scope and contradictions."""
    key = canonical_make(vehicle_make)
    if key is None:
        return False
    try:
        makes = normalize_makes(capability.supported_makes)
    except ValueError:
        return False
    if capability.supports_all_makes:
        return not makes
    return key in makes
