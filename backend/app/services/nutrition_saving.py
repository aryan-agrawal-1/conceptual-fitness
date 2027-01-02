"""Saves food and water logged in the app to Google Health, for people who turned that on.

The phone saves to Apple Health by itself, so the server only keeps whether that is on.

Google names each point itself and does not let foods with their own amounts be edited, so an edit deletes the
point and creates another. A create that was never confirmed may still have worked, so what it left behind is
looked for and deleted before trying again.
"""
from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any

from sqlalchemy import Select, and_, func, or_, select, update
from sqlalchemy.orm import Session

from app.core.config import NUTRITION_SCOPE, NUTRITION_WRITE_SCOPE, get_settings
from app.core.security import aware, utcnow
from app.google_health.client import GoogleHealthAPIError, GoogleHealthClient
from app.google_health.data_types import DATA_TYPE_SPECS
from app.models import ConnectionStatus, FoodLog, SavedNutrition, HealthConnection, WaterLog
from app.services.google_access import google_access_token
from app.services.nutrition_storage import IMPORTED, KINDS, NutritionRow
from app.services.oauth import GOOGLE_HEALTH_PROVIDER
from app.services.source_sync import account_timezone, filter_for_range

logger = logging.getLogger(__name__)

DATA_TYPES = {FoodLog: "nutrition-log", WaterLog: "hydration-log"}
SAVING_LEASE = timedelta(minutes=5)
# These can pass, or need the person, so the entry keeps waiting. Any other 4xx is about the entry itself.
RETRYABLE_CLIENT_ERRORS = {401, 403, 408, 429}


@dataclass(frozen=True)
class NutritionSavingStatus:
    enabled: bool
    needs_permission: bool
    waiting: int
    refused: int


def nutrition_saving_status(session: Session, connection: HealthConnection) -> NutritionSavingStatus:
    enabled = connection.nutrition_saving_since is not None
    waiting = refused = 0
    if enabled and connection.provider == GOOGLE_HEALTH_PROVIDER:
        for model in DATA_TYPES:
            waiting += session.scalar(select(func.count()).select_from(_waiting(connection, model).subquery()))
        refused = session.scalar(
            select(func.count()).select_from(SavedNutrition).where(
                SavedNutrition.connection_id == connection.id, SavedNutrition.refused
            )
        )
    return NutritionSavingStatus(
        enabled=enabled,
        needs_permission=enabled and lacks_write_permission(connection),
        waiting=waiting,
        refused=refused,
    )


def lacks_write_permission(connection: HealthConnection) -> bool:
    return connection.provider == GOOGLE_HEALTH_PROVIDER and NUTRITION_WRITE_SCOPE not in connection.granted_scopes


def can_save_nutrition(connection: HealthConnection) -> bool:
    return (
        connection.provider == GOOGLE_HEALTH_PROVIDER
        and connection.status == ConnectionStatus.connected
        and connection.nutrition_saving_since is not None
        and not lacks_write_permission(connection)
    )


def has_waiting_nutrition(session: Session, connection: HealthConnection) -> bool:
    return _next_waiting(session, connection) is not None


def _next_waiting(session: Session, connection: HealthConnection) -> NutritionRow | None:
    session.refresh(connection)
    if not can_save_nutrition(connection):
        return None
    logs = (session.scalar(_waiting(connection, model).limit(1)) for model in DATA_TYPES)
    return next((log for log in logs if log is not None), None)


async def save_waiting_nutrition(
    session: Session, connection: HealthConnection, client: GoogleHealthClient | None = None
) -> int:
    client = client or GoogleHealthClient()
    saved = 0
    # Looks again after letting go, for entries that arrived while another worker was turned away.
    while has_waiting_nutrition(session, connection) and _claim(session, connection):
        try:
            token = await google_access_token(session, connection, client)
            while log := _next_waiting(session, connection):
                await _save(session, connection, client, token, log)
                saved += 1
        except GoogleHealthAPIError as exc:
            session.rollback()
            if exc.status_code == 403:
                connection.granted_scopes = [
                    scope for scope in connection.granted_scopes if scope != NUTRITION_WRITE_SCOPE
                ]
                session.commit()
            raise
        finally:
            session.rollback()
            connection.nutrition_saving_active_at = None
            session.commit()
    return saved


def _claim(session: Session, connection: HealthConnection) -> bool:
    now = utcnow()
    claimed = session.execute(
        update(HealthConnection).where(
            HealthConnection.id == connection.id,
            or_(HealthConnection.nutrition_saving_active_at.is_(None),
                HealthConnection.nutrition_saving_active_at < now - SAVING_LEASE),
        ).values(nutrition_saving_active_at=now).execution_options(synchronize_session=False)
    ).rowcount
    session.commit()
    return bool(claimed)


def _waiting(connection: HealthConnection, model: type[NutritionRow]) -> Select:
    point = SavedNutrition
    return (
        select(model)
        .outerjoin(point, and_(
            point.connection_id == connection.id, point.kind == KINDS[model], point.log_id == model.id
        ))
        .where(
            model.user_id == connection.user_id,
            model.origin != IMPORTED,
            or_(
                and_(point.log_id.is_(None), model.deleted.is_(False),
                     model.edited_at >= connection.nutrition_saving_since),
                and_(point.log_id.is_not(None), point.saved_revision.is_distinct_from(model.revision)),
            ),
        )
        .order_by(model.edited_at, model.id)
    )


async def _save(
    session: Session, connection: HealthConnection, client: GoogleHealthClient, token: str, log: NutritionRow
) -> None:
    # The log can change while Google answers, so only what is read here counts as saved.
    revision, data_type = log.revision, DATA_TYPES[type(log)]
    logged_at = None if log.deleted else aware(log.logged_at).astimezone(UTC).replace(microsecond=0)
    body = None if log.deleted else _point(log, logged_at, account_timezone(session, connection))
    key = {"connection_id": connection.id, "log_id": log.id, "kind": KINDS[type(log)]}
    point = session.get(SavedNutrition, key)
    if point is None:
        point = SavedNutrition(**key)
        session.add(point)
    connection.nutrition_saving_active_at = utcnow()
    try:
        if point.creating_at is not None:
            await _delete_unconfirmed(session, connection, client, token, data_type, aware(point.creating_at))
            point.creating_at = None
        if point.name is not None:
            await client.delete_data_point(data_type, token, point.name)
            point.name = None
        if body is None:
            session.delete(point)
            session.commit()
            return
        point.creating_at = logged_at
        session.commit()
        point.name = await client.create_data_point(data_type, token, body)
        point.refused = False
    except GoogleHealthAPIError as exc:
        status = exc.status_code or 0
        if not 400 <= status < 500 or status in RETRYABLE_CLIENT_ERRORS:
            raise
        logger.warning("Google refused an entry type=%s status=%s", data_type, status)
        point.refused = True
    point.creating_at = None
    point.saved_revision = revision
    session.commit()


async def _delete_unconfirmed(
    session: Session, connection: HealthConnection, client: GoogleHealthClient, token: str,
    data_type: str, started_at: datetime,
) -> None:
    if NUTRITION_SCOPE not in connection.granted_scopes:
        return
    spec = DATA_TYPE_SPECS[data_type]
    client_id = get_settings().google_health_client_id
    known_ids = {
        name.rsplit("/", 1)[-1]
        for name in session.scalars(
            select(SavedNutrition.name).where(
                SavedNutrition.connection_id == connection.id, SavedNutrition.name.is_not(None)
            )
        )
    }
    local = started_at.astimezone(account_timezone(session, connection))
    pages = client.iter_data_point_pages_with_tokens(
        data_type, token, page_size=spec.page_size,
        filter_expr=filter_for_range(spec.filter_time_path, local - timedelta(days=1), local + timedelta(days=1)),
    )
    matches = []
    try:
        async for points, _ in pages:
            for point in points:
                interval = (point.get(spec.payload_key) or {}).get("interval") or {}
                name = point.get("name") or point.get("dataPointName")
                application = (point.get("dataSource") or {}).get("application") or {}
                if (
                    name and name.rsplit("/", 1)[-1] not in known_ids
                    and client_id and application.get("googleWebClientId") == client_id
                    and interval.get("startTime")
                    and datetime.fromisoformat(interval["startTime"]) == started_at
                ):
                    matches.append(name)
    except GoogleHealthAPIError as exc:
        if exc.status_code == 403:
            return
        raise
    for name in matches:
        await client.delete_data_point(data_type, token, name)


def _point(log: NutritionRow, started_at: datetime, zone: Any) -> dict[str, Any]:
    offset = f"{int(started_at.astimezone(zone).utcoffset().total_seconds())}s"
    values: dict[str, Any] = {
        "interval": {
            "startTime": _timestamp(started_at),
            "startUtcOffset": offset,
            "endTime": _timestamp(started_at + timedelta(seconds=1)),
            "endUtcOffset": offset,
        }
    }
    if isinstance(log, WaterLog):
        values["amountConsumed"] = {"milliliters": log.amount_ml}
        return {"dataSource": {"recordingMethod": "MANUAL"}, "hydrationLog": values}
    values["foodDisplayName"] = log.name or "Food"
    if log.meal:
        values["mealType"] = log.meal.upper()
    if log.calories_kcal is not None:
        values["energy"] = {"kcal": log.calories_kcal}
    if log.carbs_g is not None:
        values["totalCarbohydrate"] = {"grams": log.carbs_g}
    if log.fat_g is not None:
        values["totalFat"] = {"grams": log.fat_g}
    grams = {
        "PROTEIN": log.protein_g,
        "DIETARY_FIBER": log.fiber_g,
        "SUGAR": log.sugar_g,
        "SODIUM": None if log.sodium_mg is None else log.sodium_mg / 1000,
    }
    nutrients = [
        {"nutrient": nutrient, "quantity": {"grams": amount}}
        for nutrient, amount in grams.items() if amount is not None
    ]
    if nutrients:
        values["nutrients"] = nutrients
    return {"dataSource": {"recordingMethod": "MANUAL"}, "nutritionLog": values}


def _timestamp(value: datetime) -> str:
    return value.isoformat().replace("+00:00", "Z")
