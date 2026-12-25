"""Food and water logs, synced between devices the same way as the journal.

Each log is a last-write-wins register in an account-scoped change feed. A day is known once it has
any food; a day without food is unknown, never zero, and water alone does not make a day known.
"""
from __future__ import annotations

from collections.abc import Sequence
from datetime import date, datetime, timedelta, timezone
from typing import Literal
from uuid import UUID

from pydantic import AwareDatetime, Field, field_validator, model_validator
from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.security import aware, utcnow
from app.journal import JournalModel
from app.models import FoodLog, NutritionState, WaterLog, new_uuid
from app.services.journal_storage import CLOCK_TOLERANCE, JournalMutation, lock_account, oldest_first, wins

IMPORTED = "imported"
MAX_AMOUNT = 100_000
NUTRIENTS = ("calories_kcal", "protein_g", "carbs_g", "fat_g", "fiber_g", "sugar_g", "sodium_mg")
FOOD_FIELDS = ("entry_date", "logged_at", "name", "meal", *NUTRIENTS)
WATER_FIELDS = ("entry_date", "logged_at", "amount_ml")
VALUE_FIELDS = {FoodLog: FOOD_FIELDS, WaterLog: WATER_FIELDS}
KINDS = {FoodLog: "food", WaterLog: "water"}

NutritionRow = FoodLog | WaterLog
Amount = float | None


def amount_field() -> Amount:
    return Field(default=None, ge=0, le=MAX_AMOUNT, allow_inf_nan=False)


class LoggedValue(JournalModel):
    entry_date: date
    logged_at: AwareDatetime

    @field_validator("logged_at")
    @classmethod
    def in_utc(cls, value: datetime) -> datetime:
        try:
            return value.astimezone(timezone.utc)
        except OverflowError as exc:
            raise ValueError("Timestamp is out of range") from exc


class FoodValue(LoggedValue):
    origin: Literal["manual", "barcode", "label", "text", "photo", "lookup", "estimate"]
    name: str | None = Field(default=None, max_length=200)
    meal: Literal["breakfast", "lunch", "dinner", "snack"] | None = None
    calories_kcal: Amount = amount_field()
    protein_g: Amount = amount_field()
    carbs_g: Amount = amount_field()
    fat_g: Amount = amount_field()
    fiber_g: Amount = amount_field()
    sugar_g: Amount = amount_field()
    sodium_mg: Amount = amount_field()

    @field_validator("name")
    @classmethod
    def printable_name(cls, value: str | None) -> str | None:
        return clean_text(value)


class WaterValue(LoggedValue):
    origin: Literal["manual"]
    amount_ml: float = Field(gt=0, le=MAX_AMOUNT, allow_inf_nan=False)


class LogMutation(JournalMutation):
    id: str
    deleted: bool = Field(default=False, strict=True)

    @field_validator("id")
    @classmethod
    def canonical_log_id(cls, value: str) -> str:
        return str(UUID(value))

    @model_validator(mode="after")
    def value_unless_deleted(self) -> LogMutation:
        if self.deleted != (self.value is None):
            raise ValueError("A log needs a value unless it is deleted")
        return self


class FoodMutation(LogMutation):
    value: FoodValue | None = None


class WaterMutation(LogMutation):
    value: WaterValue | None = None


class NutritionSync(JournalModel):
    food: list[FoodMutation] = Field(default_factory=list, max_length=100)
    water: list[WaterMutation] = Field(default_factory=list, max_length=100)


class ImportedLogError(ValueError):
    pass


def clean_text(value: str | None, limit: int = 200) -> str | None:
    return (value or "").replace("\x00", "").strip()[:limit] or None


def lock_state(session: Session, user_id: str) -> NutritionState:
    """Holds the account's feed until commit, so revisions become visible in order."""
    locked = (
        select(NutritionState)
        .where(NutritionState.user_id == user_id)
        .with_for_update()
        .execution_options(populate_existing=True)
    )
    state = session.scalar(locked)
    if state is None:
        try:
            with session.begin_nested():
                session.add(NutritionState(user_id=user_id, revision=0))
        except IntegrityError:
            pass
        state = session.scalar(locked)
    return state


def log_payload(row: NutritionRow) -> dict:
    value = None
    if not row.deleted:
        value = {field: getattr(row, field) for field in VALUE_FIELDS[type(row)]}
        value |= {"origin": row.origin, "source_name": row.source_name, "logged_at": aware(row.logged_at)}
    return dict(kind=KINDS[type(row)], id=row.id, deleted=row.deleted, value=value,
                edited_at=aware(row.edited_at), mutation_id=row.mutation_id, revision=row.revision)


def write_log(
    state: NutritionState, row: NutritionRow, values: dict | None, *, edited_at: datetime, mutation_id: str
) -> None:
    state.revision += 1
    row.revision = state.revision
    row.edited_at, row.mutation_id = edited_at, mutation_id
    row.deleted = values is None
    for field in VALUE_FIELDS[type(row)]:
        setattr(row, field, (values or {}).get(field))


def apply_sync(session: Session, user_id: str, payload: NutritionSync) -> dict:
    """Saves the changes it can. `held_back` counts those that were stamped ahead of the clock."""
    lock_account(session, user_id)
    state = lock_state(session, user_id)
    latest = utcnow() + CLOCK_TOLERANCE
    acknowledgements = []
    held_back = 0
    for model, mutations in ((FoodLog, payload.food), (WaterLog, payload.water)):
        for mutation in oldest_first(mutations):
            if mutation.is_ahead_of(latest):
                held_back += 1
                continue
            row = session.get(model, (user_id, mutation.id))
            if row is not None and row.origin == IMPORTED:
                raise ImportedLogError("Imported logs are read only")
            if row is None or wins(mutation, row):
                if row is None:
                    row = model(user_id=user_id, id=mutation.id, origin="manual")
                    session.add(row)
                if mutation.value is not None:
                    row.origin = mutation.value.origin
                write_log(
                    state, row, mutation.value.model_dump() if mutation.value else None,
                    edited_at=mutation.edited_at, mutation_id=mutation.mutation_id,
                )
                session.flush()
            acknowledgements.append(log_payload(row))
    session.commit()
    return dict(acknowledgements=acknowledgements, held_back=held_back)


def changes(session: Session, user_id: str, after: int, limit: int) -> dict:
    lock_account(session, user_id)
    lock_state(session, user_id)
    rows = [
        log_payload(row)
        for model in VALUE_FIELDS
        for row in session.scalars(
            select(model).where(model.user_id == user_id, model.revision > after)
            .order_by(model.revision).limit(limit + 1)
        )
    ]
    session.commit()
    rows.sort(key=lambda row: row["revision"])
    page = rows[:limit]
    return dict(changes=page, cursor=page[-1]["revision"] if page else after, has_more=len(rows) > limit)


def save_imported_log(
    session: Session, model: type[NutritionRow], *, user_id: str, log_id: str,
    values: dict | None, source_name: str | None = None,
) -> None:
    """Saves what another app logged, or removes it when `values` is None."""
    state = lock_state(session, user_id)
    row = session.get(model, (user_id, log_id))
    if row is None:
        if values is None:
            return
        row = model(user_id=user_id, id=log_id, origin=IMPORTED)
        session.add(row)
    elif values is None and row.deleted:
        return
    row.source_name = clean_text(source_name, 160) if values is not None else None
    write_log(state, row, values, edited_at=utcnow(), mutation_id=new_uuid())
    session.flush()


def nutrition_days(session: Session, user_id: str, start: date, end: date) -> list[dict]:
    food = _daily_totals(session, FoodLog, NUTRIENTS, user_id, start, end)
    water = _daily_totals(session, WaterLog, ("amount_ml",), user_id, start, end)
    days = [start + timedelta(days=offset) for offset in range((end - start).days + 1)]
    return [
        {
            "date": day,
            "is_known": day in food,
            "totals": food.get(day),
            "water_ml": water[day]["amount_ml"] if day in water else None,
        }
        for day in days
    ]


def _daily_totals(
    session: Session, model: type[NutritionRow], fields: Sequence[str], user_id: str, start: date, end: date
) -> dict[date, dict[str, float | None]]:
    rows = session.execute(
        select(model.entry_date, *[func.sum(getattr(model, field)) for field in fields])
        .where(model.user_id == user_id, model.deleted.is_(False), model.entry_date.between(start, end))
        .group_by(model.entry_date)
    )
    return {day: dict(zip(fields, totals, strict=True)) for day, *totals in rows}
