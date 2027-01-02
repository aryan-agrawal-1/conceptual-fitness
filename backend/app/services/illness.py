"""Days the user logged as ill in the journal, and what they change in the scores."""
from __future__ import annotations

from collections.abc import Callable, Iterable
from dataclasses import dataclass, field
from datetime import date, timedelta

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import JournalEntry, UserProfile
from app.services.behaviour_map import BEHAVIOUR_MAP_V1
from app.services.health_dates import local_date_for_profile
from app.services.journal_answers import answer_value, hidden_inputs
from app.services.journal_catalogue import CATALOGUE_V1


ONE_DAY = timedelta(days=1)
ILLNESS_INPUTS = frozenset(BEHAVIOUR_MAP_V1.sick_inputs)
SUBSTANCE_INPUTS = frozenset(BEHAVIOUR_MAP_V1.substance_inputs)
SICK_DAY_INPUTS = ILLNESS_INPUTS | SUBSTANCE_INPUTS
ILLNESS_PREFERENCES = frozenset(
    {f"opt_in:{item.category_id}" for item in CATALOGUE_V1.behaviours if item.id in ILLNESS_INPUTS}
    | {f"pin:{item}" for item in ILLNESS_INPUTS}
)


def is_sick_day(answered_yes: Callable[[date, str], bool], day: date) -> bool:
    """Feeling unwell the day after a substance is a hangover unless a fever was logged too."""
    if answered_yes(day, "fever"):
        return True
    return answered_yes(day, "feeling_unwell") and not any(
        answered_yes(day - ONE_DAY, item) for item in SUBSTANCE_INPUTS
    )


@dataclass(frozen=True)
class IllnessLog:
    """Scores for a day only use illness logged by that day, so logging late can't rewrite the days between."""

    logged_on: dict[date, date] = field(default_factory=dict)
    answered: frozenset[date] = frozenset()

    def is_sick(self, day: date) -> bool:
        return day in self.logged_on

    def carries_over_to(self, day: date) -> bool:
        """The check-in asks about yesterday, so an illness lasts into today until today is answered."""
        return day not in self.answered and self._known(day - ONE_DAY, by=day)

    def caps_readiness(self, day: date) -> bool:
        return self.is_sick(day) or self.carries_over_to(day)

    def excludes_from_baseline(self, day: date, baseline_day: date) -> bool:
        """Leaves out sick days and the day before the first one."""
        return self._known(day, by=baseline_day) or self._known(day + ONE_DAY, by=baseline_day)

    def _known(self, day: date, *, by: date) -> bool:
        return day in self.logged_on and self.logged_on[day] <= by


def load_illness(session: Session, profile: UserProfile, start: date) -> IllnessLog:
    rows = session.execute(select(
        JournalEntry.journal_date, JournalEntry.behaviour_id, JournalEntry.normalized, JournalEntry.edited_at,
    ).where(
        JournalEntry.user_id == profile.user_id, JournalEntry.deleted.is_(False),
        JournalEntry.behaviour_id.in_(SICK_DAY_INPUTS), JournalEntry.journal_date >= start - 2 * ONE_DAY,
    )).all()
    if not any(row.behaviour_id in ILLNESS_INPUTS for row in rows):
        return IllnessLog()
    ignored = hidden_inputs(session, profile.user_id) & ILLNESS_INPUTS
    answers = {
        (row.journal_date, row.behaviour_id): (value, local_date_for_profile(profile, row.edited_at))
        for row in rows
        if row.behaviour_id not in ignored and (value := answer_value(row.normalized)) is not None
    }

    def answered_yes(day: date, item: str) -> bool:
        return bool(answers.get((day, item), (None,))[0])

    answered = frozenset(day for day, item in answers if item in ILLNESS_INPUTS)
    return IllnessLog(
        logged_on={
            day: min(answers[day, item][1] for item in ILLNESS_INPUTS if answered_yes(day, item))
            for day in answered if is_sick_day(answered_yes, day)
        },
        answered=answered,
    )


def readiness_days_affected(days: Iterable[date]) -> set[date]:
    """A substance can change whether the next day counts as sick, and a sick day can cap the day after it."""
    return {day + offset * ONE_DAY for day in days for offset in range(3)}
