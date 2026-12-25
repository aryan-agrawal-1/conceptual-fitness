from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta
from uuid import uuid4

import numpy as np

from app.models import DailySummary, JournalEntry, JournalPreference, SleepSession, User


TODAY = date(2026, 11, 1)


def entry(
    user: User, day: date, behaviour: str, value: bool, details: dict | None = None
) -> JournalEntry:
    recorded = datetime.combine(day, time(21), tzinfo=UTC)
    return JournalEntry(
        user_id=user.id,
        journal_date=day,
        behaviour_id=behaviour,
        edited_at=recorded,
        mutation_id=str(uuid4()),
        response={"recorded_at": recorded.isoformat(), "journal_date": day.isoformat()},
        normalized={
            "canonical_answer": {"type": "boolean", "value": value},
            "canonical_details": details or {},
        },
        revision=1,
    )


def preference(user: User, key: str, value: bool = True, *, revision: int = 1) -> JournalPreference:
    return JournalPreference(
        user_id=user.id,
        key=key,
        value=value,
        edited_at=datetime.now(UTC),
        mutation_id=str(uuid4()),
        revision=revision,
    )


def drinks(units: float) -> dict:
    return {"amount": {"type": "quantity", "value": units * 10.0, "unit": "mL_ethanol"}}


def night(
    user: User, day: date, *, resting_heart_rate: float, hrv: float = 60, minutes_asleep: int = 420
) -> list[SleepSession | DailySummary]:
    wake = day + timedelta(days=1)
    return [
        SleepSession(
            user_id=user.id,
            start_time=datetime.combine(day, time(23), tzinfo=UTC),
            end_time=datetime.combine(wake, time(7), tzinfo=UTC),
            civil_date=wake,
            minutes_asleep=minutes_asleep,
            minutes_in_sleep_period=480,
            is_main_sleep=True,
        ),
        DailySummary(
            user_id=user.id,
            summary_date=wake,
            resting_heart_rate=resting_heart_rate,
            heart_rate_variability=hrv,
            heart_rate_variability_type="rmssd",
            hrv_rmssd=hrv,
        ),
    ]


def seed(session, user: User, days: int = 45) -> None:
    rng = np.random.default_rng(0)
    first = TODAY - timedelta(days=days)
    for offset in range(days + 2):
        day = first + timedelta(days=offset)
        drank = bool(rng.random() < 0.5)
        if day < TODAY:
            session.add(entry(user, day, "alcohol", drank, drinks(4) if drank else {}))
            session.add(entry(user, day, "usual_medication", bool(rng.random() < 0.6)))
        minutes_asleep = int(420 + rng.normal(0, 30))
        resting_heart_rate = 55 + rng.normal(0, 1.5) + (3 if drank else 0)
        session.add_all(
            night(
                user,
                day,
                resting_heart_rate=resting_heart_rate,
                hrv=60 + rng.normal(0, 5),
                minutes_asleep=minutes_asleep,
            )
        )
    session.add(preference(user, "opt_in:substances"))
    session.add(preference(user, "opt_in:medication_supplements"))
    session.commit()
