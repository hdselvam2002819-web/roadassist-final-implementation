import re

from .models import TroubleshootingRule


def normalize_text(value):
    value = value or ''
    value = value.lower()
    value = re.sub(r'\s+', ' ', value)
    return value.strip()


def extract_keywords(rule):
    return [
        normalize_text(keyword)
        for keyword in rule.symptom_keywords.split(',')
        if normalize_text(keyword)
    ]


def count_keyword_matches(rule, combined_text):
    keywords = extract_keywords(rule)

    if not keywords:
        return 0

    return sum(
        1
        for keyword in keywords
        if keyword in combined_text
    )


def select_best_rule(rules, combined_text):
    scored_rules = []

    for rule in rules:
        keyword_score = count_keyword_matches(
            rule,
            combined_text,
        )

        if keyword_score > 0:
            scored_rules.append(
                (rule, keyword_score)
            )

    if not scored_rules:
        return None

    scored_rules.sort(
        key=lambda result: (
            -result[1],
            result[0].priority,
            result[0].id,
        )
    )

    return scored_rules[0][0]


def find_troubleshooting_rule(
    issue_category,
    possible_fault_area,
    description,
    symptoms,
):
    """
    Select one deterministic rule using category, fault area,
    keyword matches, priority, and database ID.

    This returns preliminary rule-based guidance, not a confirmed
    mechanical diagnosis.
    """
    combined_text = normalize_text(
        f'{description} {symptoms}'
    )

    rules = (
        TroubleshootingRule.objects
        .filter(
            is_active=True,
            issue_category=issue_category,
        )
        .select_related(
            'issue_category',
            'fault_area',
        )
    )

    if possible_fault_area is not None:
        exact_rules = rules.filter(
            fault_area=possible_fault_area
        )

        exact_match = select_best_rule(
            exact_rules,
            combined_text,
        )

        if exact_match is not None:
            return exact_match

        general_rules = rules.filter(
            fault_area__isnull=True
        )

        return select_best_rule(
            general_rules,
            combined_text,
        )

    general_rules = rules.filter(
        fault_area__isnull=True
    )

    return select_best_rule(
        general_rules,
        combined_text,
    )