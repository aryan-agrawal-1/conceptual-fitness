from __future__ import annotations

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import JournalPreference
from app.services.journal_catalogue import CATALOGUE_V1, SENSITIVE_CATEGORIES


def answer_value(normalized: dict | None) -> float | None:
    answer = (normalized or {}).get("canonical_answer")
    if not answer or answer.get("type") == "text":
        return None
    value = answer.get("value")
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    return float(value) if isinstance(value, (int, float)) else None


def turned_off_inputs(preferences: dict[str, bool]) -> frozenset[str]:
    off = set()
    for behaviour in CATALOGUE_V1.behaviours:
        if behaviour.category_id not in SENSITIVE_CATEGORIES:
            continue
        if (preferences.get(f"opt_in:{behaviour.category_id}") is False
                or preferences.get(f"pin:{behaviour.id}") is False):
            off.add(behaviour.id)
    return frozenset(off)


def hidden_inputs(session: Session, user_id: str) -> frozenset[str]:
    return turned_off_inputs({row.key: row.value for row in session.scalars(
        select(JournalPreference).where(JournalPreference.user_id == user_id)
    )})
