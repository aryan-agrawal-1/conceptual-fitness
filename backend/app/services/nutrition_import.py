from __future__ import annotations

import math
from typing import Any
from uuid import NAMESPACE_OID, uuid5

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import FoodLog, RawHealthRecord, WaterLog
from app.services.nutrition_storage import MAX_AMOUNT, NUTRIENTS, clean_text, lock_state, save_imported_log

APPLE_FOOD = "HKCorrelationTypeIdentifierFood"
APPLE_WATER = "HKQuantityTypeIdentifierDietaryWater"
APPLE_NUTRITION_TYPES = frozenset({APPLE_FOOD, APPLE_WATER})
GOOGLE_WATER = "hydration-log"
APPLE_FOOD_NAME = "HKFoodType"
GOOGLE_MEALS = {
    "BREAKFAST": "breakfast",
    "LUNCH": "lunch",
    "DINNER": "dinner",
    "SNACK": "snack",
    "BEFORE_BREAKFAST": "snack",
    "BEFORE_LUNCH": "snack",
    "BEFORE_DINNER": "snack",
    "AFTER_DINNER": "snack",
}
GOOGLE_PLATFORMS = {
    "FITBIT": "Fitbit",
    "FITBIT_WEB_API": "Fitbit",
    "HEALTH_KIT": "Apple Health",
    "HEALTH_CONNECT": "Health Connect",
}


def import_google_nutrition(session: Session, record: RawHealthRecord, payload: dict[str, Any]) -> None:
    if record.data_type == GOOGLE_WATER:
        amount = _amount((payload.get("amountConsumed") or {}).get("milliliters"))
        model, values = WaterLog, {"amount_ml": amount}
        is_usable = bool(amount)
    else:
        model, values = FoodLog, _google_food(payload)
        is_usable = True
    if record.start_time is None or record.civil_date is None:
        is_usable = False
    _save(
        session, model, record, record.id, values if is_usable else None,
        source_name=GOOGLE_PLATFORMS.get(record.source_platform, "Google Health"),
    )


def _google_food(payload: dict[str, Any]) -> dict[str, Any]:
    grams = {
        item.get("nutrient"): _amount((item.get("quantity") or {}).get("grams"))
        for item in payload.get("nutrients") or []
    }
    sodium = grams.get("SODIUM")
    carbs = _amount((payload.get("totalCarbohydrate") or {}).get("grams"))
    fat = _amount((payload.get("totalFat") or {}).get("grams"))
    # Google fills carbs and fat with zeros when only calories were logged.
    if not grams and not carbs and not fat:
        carbs = fat = None
    return {
        "name": clean_text(payload.get("foodDisplayName")),
        "meal": GOOGLE_MEALS.get(payload.get("mealType")),
        "calories_kcal": _amount((payload.get("energy") or {}).get("kcal")),
        "protein_g": grams.get("PROTEIN"),
        "carbs_g": carbs if carbs is not None else grams.get("CARBOHYDRATES"),
        "fat_g": fat,
        "fiber_g": grams.get("DIETARY_FIBER"),
        "sugar_g": grams.get("SUGAR"),
        "sodium_mg": sodium * 1000 if sodium is not None else None,
    }


def remove_imported_nutrition(session: Session, user_id: str, raw_record_ids: list[str]) -> None:
    for model in (FoodLog, WaterLog):
        for log_id in session.scalars(
            select(model.id).where(model.user_id == user_id, model.id.in_(raw_record_ids))
        ).all():
            save_imported_log(session, model, user_id=user_id, log_id=log_id, values=None)


def import_apple_nutrition(session: Session, records: list[RawHealthRecord]) -> None:
    standalone = {}
    for record in records:
        sample = record.raw_json
        if record.data_type == APPLE_WATER:
            amount = _amount(sample.get("value")) if sample.get("unit") == "mL" else None
            _save(session, WaterLog, record, record.id, {"amount_ml": amount} if amount else None)
        elif sample.get("standalone"):
            standalone[_standalone_log_id(record)] = record
        else:
            _save(session, FoodLog, record, record.id, _apple_food([record]))
    for record in standalone.values():
        _rebuild_standalone_food(session, record)


def remove_apple_nutrition(session: Session, records: list[RawHealthRecord]) -> None:
    """Call before the raw records are deleted."""
    removed_ids = [record.id for record in records]
    remove_imported_nutrition(session, records[0].user_id, removed_ids)
    standalone = {
        _standalone_log_id(record): record
        for record in records
        if record.data_type == APPLE_FOOD and record.raw_json.get("standalone")
    }
    for record in standalone.values():
        _rebuild_standalone_food(session, record, removed_ids)


def _standalone_log_id(record: RawHealthRecord) -> str:
    sample = record.raw_json
    source = (sample.get("source") or {}).get("bundle_id")
    return str(uuid5(
        NAMESPACE_OID,
        f"{record.connection_id}:{source}:{sample['start']}:{sample['end']}:{_apple_food_name(record) or ''}",
    ))


def _apple_food_name(record: RawHealthRecord) -> str | None:
    name = (record.raw_json.get("metadata") or {}).get(APPLE_FOOD_NAME)
    return clean_text(str(name)) if name is not None else None


def _rebuild_standalone_food(
    session: Session, record: RawHealthRecord, removed_ids: list[str] | None = None
) -> None:
    """Some apps save each nutrient of a food separately, linked only by the app, the time and any name."""
    # Uploads can run at the same time, so the parts are read only once no other upload can add to them.
    lock_state(session, record.user_id)
    log_id = _standalone_log_id(record)
    parts = [
        other
        for other in session.scalars(
            select(RawHealthRecord).where(
                RawHealthRecord.connection_id == record.connection_id,
                RawHealthRecord.data_type == APPLE_FOOD,
                RawHealthRecord.start_time == record.start_time,
                RawHealthRecord.id.not_in(removed_ids or []),
            )
        )
        if other.raw_json.get("standalone") and _standalone_log_id(other) == log_id
    ]
    _save(session, FoodLog, record, log_id, _apple_food(parts) if parts else None)


def _apple_food(records: list[RawHealthRecord]) -> dict[str, Any]:
    values: dict[str, Any] = {"name": None}
    for record in records:
        values["name"] = values["name"] or _apple_food_name(record)
        for nutrient, raw_amount in (record.raw_json.get("nutrients") or {}).items():
            amount = _amount(raw_amount)
            if nutrient in NUTRIENTS and amount is not None:
                values[nutrient] = values.get(nutrient, 0) + amount
    return values


def _save(
    session: Session, model: type[FoodLog] | type[WaterLog], record: RawHealthRecord, log_id: str,
    values: dict[str, Any] | None, *, source_name: str | None = None,
) -> None:
    if values is not None:
        values = {"entry_date": record.civil_date, "logged_at": record.start_time, **values}
    save_imported_log(
        session, model, user_id=record.user_id, log_id=log_id, values=values, connection_id=record.connection_id,
        source_name=source_name or (record.raw_json.get("source") or {}).get("name"),
    )


def _amount(value: Any) -> float | None:
    try:
        amount = float(value)
    except (TypeError, ValueError):
        return None
    return amount if math.isfinite(amount) and 0 <= amount <= MAX_AMOUNT else None
