"""Atomic per-item LWW registers and a durable, account-scoped change feed.

Completion is deliberately separate from response persistence, and streaks are not stored
here. Every accepted change to a statistical input invalidates future journal analyses in the
same transaction; notes and completion do not, because neither is an observation the analysis uses.

A change stamped ahead of the server's clock is held back, not saved, so it can't win over later
edits. The rest of its batch is still saved, and the client sends the held back changes again.
"""
from __future__ import annotations

from datetime import date, datetime, timedelta, timezone
from uuid import UUID

from pydantic import AwareDatetime, Field, StrictBool, field_validator, model_validator
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.core.security import aware, utcnow
from app.journal import JournalModel, ManualJournalResponse, TimezoneName
from app.models import JournalCompletion, JournalEntry, JournalPreference, JournalState, User
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.illness import ILLNESS_PREFERENCES, SICK_DAY_INPUTS, load_illness
from app.services.journal_catalogue import (
    AI_CONSENT_KEYS, CATALOGUE_V1, CATALOGUES, SENSITIVE_CATEGORIES, STATISTICAL_BEHAVIOURS,
    normalize_journal_response,
)
from app.services.score_data import BASELINE_WINDOW
from app.services.scores import rebuild_after_illness_change


CLOCK_AHEAD = "clock_ahead"
CLOCK_TOLERANCE = timedelta(minutes=5)
PRIVATE_STATISTICAL_INPUTS = tuple(
    item for item in CATALOGUE_V1.behaviours
    if item.category_id in SENSITIVE_CATEGORIES and item.id in STATISTICAL_BEHAVIOURS
)
PRIVATE_INPUT_KEYS = frozenset(
    {f"opt_in:{item.category_id}" for item in PRIVATE_STATISTICAL_INPUTS}
    | {f"pin:{item.id}" for item in PRIVATE_STATISTICAL_INPUTS}
)


class JournalMutation(JournalModel):
    edited_at: AwareDatetime
    mutation_id: str

    @field_validator("mutation_id")
    @classmethod
    def canonical_id(cls, value: str) -> str:
        return str(UUID(value))

    @field_validator("edited_at")
    @classmethod
    def in_utc(cls, value: datetime) -> datetime:
        try:
            return value.astimezone(timezone.utc)
        except OverflowError as exc:
            raise ValueError("Timestamp is out of range") from exc

    def is_ahead_of(self, latest: datetime) -> bool:
        return self.edited_at > latest


class EntryMutation(JournalMutation):
    journal_date: date
    behaviour_id: str = Field(min_length=1, max_length=80)
    deleted: StrictBool = False
    response: ManualJournalResponse | None = None

    @model_validator(mode="after")
    def matching_response(self) -> EntryMutation:
        if self.deleted:
            if self.response is not None:
                raise ValueError("Deletion cannot include an answer")
        elif (self.response is None or self.response.journal_date != self.journal_date
              or self.response.behaviour_id != self.behaviour_id):
            raise ValueError("Response must match its journal key")
        return self


class PreferenceMutation(JournalMutation):
    key: str = Field(min_length=1, max_length=100)
    value: StrictBool

    @field_validator("key")
    @classmethod
    def known_key(cls, value: str) -> str:
        keys = {f"pin:{item.id}" for item in CATALOGUE_V1.behaviours}
        keys |= {f"opt_in:{item}" for item in SENSITIVE_CATEGORIES} | AI_CONSENT_KEYS
        if value not in keys:
            raise ValueError("Unknown journal preference")
        return value


class CompletionMutation(JournalMutation):
    journal_date: date
    completed: StrictBool
    first_completed_at: AwareDatetime
    timezone: TimezoneName

    @field_validator("first_completed_at")
    @classmethod
    def first_completion_in_utc(cls, value: datetime) -> datetime:
        return cls.in_utc(value)

    def is_ahead_of(self, latest: datetime) -> bool:
        return max(self.edited_at, self.first_completed_at) > latest


class JournalSync(JournalModel):
    entries: list[EntryMutation] = Field(default_factory=list, max_length=100)
    preferences: list[PreferenceMutation] = Field(default_factory=list, max_length=100)
    completions: list[CompletionMutation] = Field(default_factory=list, max_length=100)

    @property
    def size(self) -> int:
        return len(self.entries) + len(self.preferences) + len(self.completions)


JournalRow = JournalEntry | JournalPreference | JournalCompletion


def wins(mutation: JournalMutation, row: JournalRow) -> bool:
    return (mutation.edited_at, mutation.mutation_id) > (aware(row.edited_at), row.mutation_id)


def entry_payload(row: JournalEntry) -> dict:
    return dict(kind="entry", journal_date=row.journal_date, behaviour_id=row.behaviour_id,
                edited_at=aware(row.edited_at), mutation_id=row.mutation_id, deleted=row.deleted,
                response=row.response, revision=row.revision)


def preference_payload(row: JournalPreference) -> dict:
    return dict(kind="preference", key=row.key, value=row.value, edited_at=aware(row.edited_at),
                mutation_id=row.mutation_id, revision=row.revision)


def completion_payload(row: JournalCompletion) -> dict:
    return dict(kind="completion", journal_date=row.journal_date, completed=row.completed,
                first_completed_at=aware(row.first_completed_at), timezone=row.timezone,
                edited_at=aware(row.edited_at), mutation_id=row.mutation_id, revision=row.revision)


def saved_row(session: Session, model: type[JournalRow], user_id: str, **key) -> JournalRow | None:
    return session.scalar(select(model).filter_by(user_id=user_id, **key))


def oldest_first(mutations: list[JournalMutation]) -> list[JournalMutation]:
    return sorted(mutations, key=lambda item: (item.edited_at, item.mutation_id))


def without_ahead_changes(payload: JournalSync) -> JournalSync:
    latest = utcnow() + CLOCK_TOLERANCE
    preferences = [item for item in payload.preferences if not item.is_ahead_of(latest)]
    held_back_keys = {item.key for item in payload.preferences if item.is_ahead_of(latest)}
    categories = {item.id: item.category_id for item in CATALOGUE_V1.behaviours}
    return JournalSync(
        preferences=preferences,
        # An answer that arrives with its category's opt-in can't be saved before it.
        entries=[
            item for item in payload.entries
            if not item.is_ahead_of(latest)
            and (item.deleted or f"opt_in:{categories.get(item.behaviour_id)}" not in held_back_keys)
        ],
        completions=[item for item in payload.completions if not item.is_ahead_of(latest)],
    )


def apply_completion(session: Session, state: JournalState, user_id: str, mutation: CompletionMutation) -> dict:
    """The current state is last-write-wins; the earliest completion always survives.

    Later edits can make a day incomplete without losing the moment it was first completed,
    which is what lets streak calculation keep days already earned.
    """
    row = saved_row(session, JournalCompletion, user_id, journal_date=mutation.journal_date)
    newer = row is None or wins(mutation, row)
    earlier = row is not None and mutation.first_completed_at < aware(row.first_completed_at)
    if newer or earlier:
        state.revision += 1
        if row is None:
            row = JournalCompletion(user_id=user_id, journal_date=mutation.journal_date,
                                    first_completed_at=mutation.first_completed_at,
                                    timezone=mutation.timezone)
        if newer:
            row.completed = mutation.completed
            row.edited_at, row.mutation_id = mutation.edited_at, mutation.mutation_id
        if earlier:
            row.first_completed_at, row.timezone = mutation.first_completed_at, mutation.timezone
        row.revision = state.revision
        session.add(row)
        session.flush()
    return completion_payload(row)


def metadata(session: Session, user_id: str) -> dict:
    profile = get_or_create_profile(session, user_id)
    state = session.get(JournalState, user_id)
    return dict(timezone=profile.timezone, today=local_date_for_profile(profile),
                catalogue_version=max(CATALOGUES),
                goals=[goal for goal in [profile.fitness_goal, *(profile.secondary_goals or [])] if goal],
                analysis_revision=state.analysis_revision if state else 0)


class JournalAccountUnavailable(RuntimeError):
    pass


def lock_account(session: Session, user_id: str) -> None:
    account = session.execute(select(User.deletion_scheduled_for).where(
        User.id == user_id,
    ).with_for_update()).one_or_none()
    if account is None or account[0] is not None:
        raise JournalAccountUnavailable


def apply_sync(session: Session, user_id: str, payload: JournalSync) -> dict:
    """Saves the changes it can. `held_back` counts those that were stamped ahead of the clock."""
    received = payload.size
    payload = without_ahead_changes(payload)
    lock_account(session, user_id)
    state = session.get(JournalState, user_id)
    if state is None:
        state = JournalState(user_id=user_id, revision=0, analysis_revision=0)
        session.add(state)
    sick_day_entries = {item.journal_date for item in payload.entries if item.behaviour_id in SICK_DAY_INPUTS}
    may_change_illness = bool(sick_day_entries) or any(
        item.key in ILLNESS_PREFERENCES for item in payload.preferences
    )
    profile = get_or_create_profile(session, user_id)
    illness_from = local_date_for_profile(profile) - BASELINE_WINDOW
    illness_before = load_illness(session, profile, illness_from) if may_change_illness else None
    acknowledgements = []
    inputs_toggled = False
    for mutation in oldest_first(payload.preferences):
        row = saved_row(session, JournalPreference, user_id, key=mutation.key)
        if row is None or wins(mutation, row):
            state.revision += 1
            if row is None:
                row = JournalPreference(user_id=user_id, key=mutation.key)
            inputs_toggled = inputs_toggled or (
                row.value != mutation.value and mutation.key in PRIVATE_INPUT_KEYS
            )
            row.value = mutation.value
            row.edited_at, row.mutation_id = mutation.edited_at, mutation.mutation_id
            row.revision = state.revision
            session.add(row)
            session.flush()
        acknowledgements.append(preference_payload(row))
    opted_in = {row.key.removeprefix("opt_in:") for row in session.scalars(
        select(JournalPreference).where(JournalPreference.user_id == user_id,
                                        JournalPreference.value.is_(True))
    ) if row.key.startswith("opt_in:")}
    known = {item.id for item in CATALOGUE_V1.behaviours}
    changed_days = set()
    for mutation in oldest_first(payload.entries):
        if mutation.behaviour_id not in known:
            raise ValueError("unknown_behaviour")
        row = saved_row(session, JournalEntry, user_id, journal_date=mutation.journal_date,
                        behaviour_id=mutation.behaviour_id)
        if row is None or wins(mutation, row):
            normalized = None if mutation.deleted else normalize_journal_response(
                mutation.response, opted_in_categories=opted_in,
            ).model_dump(mode="json")
            state.revision += 1
            if row is None:
                row = JournalEntry(user_id=user_id, journal_date=mutation.journal_date,
                                   behaviour_id=mutation.behaviour_id)
            row.edited_at, row.mutation_id = mutation.edited_at, mutation.mutation_id
            row.deleted = mutation.deleted
            row.response = mutation.response.model_dump(mode="json") if mutation.response else None
            row.normalized = normalized
            row.revision = state.revision
            session.add(row)
            if mutation.behaviour_id in STATISTICAL_BEHAVIOURS:
                changed_days.add(mutation.journal_date)
            session.flush()
        acknowledgements.append(entry_payload(row))
    for mutation in oldest_first(payload.completions):
        acknowledgements.append(apply_completion(session, state, user_id, mutation))
    if inputs_toggled and not changed_days:
        state.analysis_revision += 1
    if changed_days:
        state.analysis_revision += 1
        state.analysis_dirty_from = min(changed_days | (
            {state.analysis_dirty_from} if state.analysis_dirty_from else set()
        ))
    session.flush()
    scores_changed = illness_before is not None and rebuild_after_illness_change(
        session, user_id=user_id, before=illness_before,
        after=load_illness(session, profile, illness_from), changed_days=sick_day_entries,
    )
    result = dict(acknowledgements=acknowledgements, scores_changed=scores_changed, held_back=received - payload.size,
                  **metadata(session, user_id))
    session.commit()
    return result


def changes(session: Session, user_id: str, after: int, limit: int) -> dict:
    lock_account(session, user_id)
    payloads = {JournalEntry: entry_payload, JournalPreference: preference_payload,
                JournalCompletion: completion_payload}
    rows = []
    for model, payload in payloads.items():
        rows += [payload(row) for row in session.scalars(select(model).where(
            model.user_id == user_id, model.revision > after,
        ).order_by(model.revision).limit(limit + 1))]
    rows.sort(key=lambda row: row["revision"])
    page = rows[:limit]
    cursor = page[-1]["revision"] if page else after
    return dict(changes=page, cursor=cursor, has_more=len(rows) > limit,
                **metadata(session, user_id))
