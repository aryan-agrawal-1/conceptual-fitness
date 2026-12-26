"""Food and water logs and daily goals, synced between devices the same way as the journal.

Each log is a last-write-wins register in an account-scoped change feed. A day is known once it has
any food; a day without food is unknown, never zero, and water alone does not make a day known.

The same food or drink can be imported through two connections, because Google Health also saves to
Apple Health. Both logs are kept, and all but the last one imported are marked as copies and left out
of totals. The mark is permanent, so deleting the counted log never brings a copy back.

A goal lasts from its start date until the next one starts, so past days keep the goal they had.
"""
from __future__ import annotations

from collections.abc import Sequence
from datetime import date, datetime, timedelta, timezone
from statistics import linear_regression, median
from typing import Literal
from uuid import UUID

from pydantic import AwareDatetime, Field, field_validator, model_validator
from sqlalchemy import ColumnElement, and_, func, or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session, aliased

from app.core.security import aware, utcnow
from app.journal import JournalModel
from app.models import DailySummary, FoodLog, NutritionGoal, NutritionState, WaterLog, new_uuid
from app.services.journal_storage import CLOCK_TOLERANCE, JournalMutation, lock_account, oldest_first, wins

IMPORTED = "imported"
MAX_AMOUNT = 100_000
COPY_WINDOW = timedelta(minutes=1)
COPY_AMOUNT_TOLERANCE = 1
NUTRIENTS = ("calories_kcal", "protein_g", "carbs_g", "fat_g", "fiber_g", "sugar_g", "sodium_mg")
FOOD_FIELDS = ("entry_date", "logged_at", "name", "meal", *NUTRIENTS)
GOAL_FIELDS = ("balance_from_kcal", "balance_to_kcal", "protein_g", "carbs_g", "fat_g")
MAX_BALANCE = 5_000
BURN_DAYS = 14
MIN_TREND_DAYS = 7
MIN_ACTIVE_SPREAD = 100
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


def goal_field() -> Amount:
    return Field(default=None, ge=1, le=MAX_AMOUNT, allow_inf_nan=False)


def balance_field() -> int | None:
    return Field(default=None, ge=-MAX_BALANCE, le=MAX_BALANCE)


class GoalValue(JournalModel):
    balance_from_kcal: int | None = balance_field()
    balance_to_kcal: int | None = balance_field()
    protein_g: Amount = goal_field()
    carbs_g: Amount = goal_field()
    fat_g: Amount = goal_field()

    @model_validator(mode="after")
    def balance_is_a_range(self) -> GoalValue:
        ends = (self.balance_from_kcal, self.balance_to_kcal)
        if (None in ends and ends != (None, None)) or (None not in ends and ends[0] > ends[1]):
            raise ValueError("A calorie goal needs two ends in order")
        return self


class GoalMutation(JournalMutation):
    start_date: date
    value: GoalValue


class NutritionSync(JournalModel):
    food: list[FoodMutation] = Field(default_factory=list, max_length=100)
    water: list[WaterMutation] = Field(default_factory=list, max_length=100)
    goals: list[GoalMutation] = Field(default_factory=list, max_length=100)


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


def log_payload(row: NutritionRow, completed: dict | None = None) -> dict:
    value = None
    if not row.deleted:
        value = {field: getattr(row, field) for field in VALUE_FIELDS[type(row)]} | (completed or {})
        value |= {"origin": row.origin, "source_name": row.source_name, "logged_at": aware(row.logged_at)}
    return dict(kind=KINDS[type(row)], id=row.id, deleted=row.deleted, copy_of=row.copy_of, value=value,
                edited_at=aware(row.edited_at), mutation_id=row.mutation_id, revision=row.revision)


def goal_payload(row: NutritionGoal) -> dict:
    return dict(kind="goal", start_date=row.start_date, value={field: getattr(row, field) for field in GOAL_FIELDS},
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
    for goal in oldest_first(payload.goals):
        if goal.is_ahead_of(latest):
            held_back += 1
            continue
        row = session.get(NutritionGoal, (user_id, goal.start_date))
        if row is None or wins(goal, row):
            if row is None:
                row = NutritionGoal(user_id=user_id, start_date=goal.start_date)
                session.add(row)
            state.revision += 1
            row.revision = state.revision
            row.edited_at, row.mutation_id = goal.edited_at, goal.mutation_id
            for field, amount in goal.value.model_dump().items():
                setattr(row, field, amount)
            session.flush()
        acknowledgements.append(goal_payload(row))
    session.commit()
    return dict(acknowledgements=acknowledgements, held_back=held_back)


def changes(session: Session, user_id: str, after: int, limit: int) -> dict:
    lock_account(session, user_id)
    lock_state(session, user_id)
    rows = []
    for model in VALUE_FIELDS:
        completed = completed_fields(model)
        rows += [
            log_payload(row, dict(zip(completed, values, strict=True)))
            for row, *values in session.execute(
                select(model, *completed.values()).where(model.user_id == user_id, model.revision > after)
                .order_by(model.revision).limit(limit + 1)
            )
        ]
    rows += [
        goal_payload(row)
        for row in session.scalars(
            select(NutritionGoal).where(NutritionGoal.user_id == user_id, NutritionGoal.revision > after)
            .order_by(NutritionGoal.revision).limit(limit + 1)
        )
    ]
    session.commit()
    rows.sort(key=lambda row: row["revision"])
    page = rows[:limit]
    return dict(changes=page, cursor=page[-1]["revision"] if page else after, has_more=len(rows) > limit)


def save_imported_log(
    session: Session, model: type[NutritionRow], *, user_id: str, log_id: str,
    values: dict | None, source_name: str | None = None, connection_id: str | None = None,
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
    row.connection_id = connection_id or row.connection_id
    write_log(state, row, values, edited_at=utcnow(), mutation_id=new_uuid())
    session.flush()
    _count_instead_of_copies(session, state, row)


def _count_instead_of_copies(session: Session, state: NutritionState, row: NutritionRow) -> None:
    """Only the connected source writes, so the log it wrote last is the one that is up to date."""
    if row.copy_of is not None:
        counted_id = row.copy_of
    elif row.deleted or _copies(session, row, row.id):
        return
    else:
        counted_id = _same_entry_from_another_connection(session, row)
    if counted_id is None:
        return
    counted = session.get(type(row), (row.user_id, counted_id))
    others = [counted, *(copy for copy in _copies(session, row, counted_id) if copy.id != row.id)]
    row.copy_of = None
    for other in others:
        other.copy_of = row.id
        state.revision += 1
        other.revision = state.revision
    session.flush()


def _copies(session: Session, row: NutritionRow, counted_id: str) -> Sequence[NutritionRow]:
    model = type(row)
    return session.scalars(
        select(model).where(model.user_id == row.user_id, model.copy_of == counted_id)
    ).all()


def _same_entry_from_another_connection(session: Session, row: NutritionRow) -> str | None:
    model = type(row)
    copy = aliased(model)
    logged_at, day = aware(row.logged_at), timedelta(days=1)
    has_copy_from_this_connection = (
        select(copy.id)
        .where(copy.user_id == row.user_id, copy.copy_of == model.id, copy.connection_id == row.connection_id)
        .exists()
    )
    candidates = session.scalars(
        select(model).where(
            model.user_id == row.user_id,
            model.origin == IMPORTED,
            model.deleted.is_(False),
            model.copy_of.is_(None),
            model.connection_id != row.connection_id,
            model.entry_date.between(row.entry_date - day, row.entry_date + day),
            ~has_copy_from_this_connection,
        ).order_by(model.id)
    )
    gaps = {
        other.id: abs(aware(other.logged_at) - logged_at) for other in candidates if _is_same_entry(row, other)
    }
    closest = min(gaps, key=gaps.get, default=None)
    return closest if closest is not None and gaps[closest] < COPY_WINDOW else None


def _is_same_entry(row: NutritionRow, other: NutritionRow) -> bool:
    if isinstance(row, WaterLog):
        return abs(row.amount_ml - other.amount_ml) <= COPY_AMOUNT_TOLERANCE
    if _plain_name(row.name) != _plain_name(other.name):
        return False
    if row.calories_kcal is None or other.calories_kcal is None:
        return row.name is not None and row.calories_kcal == other.calories_kcal
    return abs(row.calories_kcal - other.calories_kcal) <= COPY_AMOUNT_TOLERANCE


def _plain_name(name: str | None) -> str:
    return " ".join((name or "").casefold().split())


def completed_fields(model: type[NutritionRow]) -> dict[str, ColumnElement]:
    """What a counted food is missing but its copy has, such as sugar, which Google keeps from Apple Health."""
    if model is WaterLog:
        return {}
    copy = aliased(FoodLog)
    is_copy = and_(copy.user_id == FoodLog.user_id, copy.copy_of == FoodLog.id)
    # An edited amount makes the copy's nutrients out of date, but not its meal.
    has_same_amount = or_(
        func.abs(copy.calories_kcal - FoodLog.calories_kcal) <= COPY_AMOUNT_TOLERANCE,
        and_(copy.calories_kcal.is_(None), FoodLog.calories_kcal.is_(None)),
    )
    conditions = {"meal": is_copy} | {field: and_(is_copy, has_same_amount) for field in NUTRIENTS}
    return {
        field: func.coalesce(
            getattr(FoodLog, field),
            select(func.max(getattr(copy, field))).where(condition).correlate(FoodLog).scalar_subquery(),
        )
        for field, condition in conditions.items()
    }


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


def estimated_burn(recent: list[tuple[float, float]], active: float) -> float:
    """The total burned on a day with this much activity, from recent days' active and total calories.

    Totals can rise faster than active calories, because trackers count some of the extra burn as resting.
    """
    actives, totals = zip(*recent, strict=True)
    slope = 1.0
    if len(recent) >= MIN_TREND_DAYS and max(actives) - min(actives) >= MIN_ACTIVE_SPREAD:
        slope = min(max(linear_regression(actives, totals).slope, 1.0), 2.0)
    return median(total - slope * day_active for day_active, total in recent) + slope * active


def burned_days(session: Session, user_id: str, start: date, end: date, today: date) -> list[dict]:
    """Calories burned each day.

    Today is an estimate for the whole day, from the last two weeks and today's activity so far.
    """
    summaries = {
        day: (total, active)
        for day, total, active in session.execute(
            select(DailySummary.summary_date, DailySummary.total_calories, DailySummary.active_calories).where(
                DailySummary.user_id == user_id,
                DailySummary.summary_date.between(min(start, today - timedelta(days=BURN_DAYS)), today),
            )
        )
    }
    recent = [
        (active, total)
        for day, (total, active) in summaries.items()
        if today - timedelta(days=BURN_DAYS) <= day < today and total is not None and active is not None
    ]
    days = []
    for offset in range((end - start).days + 1):
        day = start + timedelta(days=offset)
        burned, active = summaries.get(day, (None, None))
        if day == today:
            burned = max(estimated_burn(recent, active or 0), burned or 0) if recent else None
        days.append({"date": day, "burned_kcal": burned, "is_estimate": day == today})
    return days


def _daily_totals(
    session: Session, model: type[NutritionRow], fields: Sequence[str], user_id: str, start: date, end: date
) -> dict[date, dict[str, float | None]]:
    completed = completed_fields(model)
    rows = session.execute(
        select(model.entry_date, *[func.sum(completed.get(field, getattr(model, field))) for field in fields])
        .where(
            model.user_id == user_id, model.deleted.is_(False), model.copy_of.is_(None),
            model.entry_date.between(start, end),
        )
        .group_by(model.entry_date)
    )
    return {day: dict(zip(fields, totals, strict=True)) for day, *totals in rows}
