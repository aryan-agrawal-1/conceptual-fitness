from __future__ import annotations

import logging
from datetime import date, timedelta

from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.routing import APIRoute

from app.api.deps import CurrentUser, DbSession
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.journal_storage import CLOCK_AHEAD, JournalAccountUnavailable
from app.services.nutrition_storage import (
    ImportedLogError,
    NotImportedError,
    NutritionSync,
    apply_sync,
    burned_days,
    changes,
    nutrition_days,
)
from app.tasks.nutrition_saving import enqueue_nutrition_saving

logger = logging.getLogger(__name__)

MAX_DAYS = 366


class NutritionRoute(APIRoute):
    def get_route_handler(self):
        handler = super().get_route_handler()

        async def handler_without_echoed_values(request: Request):
            try:
                return await handler(request)
            except RequestValidationError as exc:
                logger.warning("Nutrition request rejected reason=invalid_schema")
                raise HTTPException(422, "Invalid nutrition request") from exc
            except JournalAccountUnavailable:
                raise HTTPException(401, "Account is unavailable") from None

        return handler_without_echoed_values


router = APIRouter(prefix="/nutrition", tags=["nutrition"], route_class=NutritionRoute)


@router.post("/sync")
def synchronize(payload: NutritionSync, session: DbSession, user: CurrentUser) -> dict:
    try:
        result = apply_sync(session, user.id, payload)
    except ImportedLogError as exc:
        logger.warning("Nutrition sync rejected reason=imported_log")
        raise HTTPException(422, {"code": "imported_log", "message": "Imported logs are read only."}) from exc
    except NotImportedError as exc:
        logger.warning("Nutrition sync rejected reason=not_imported")
        raise HTTPException(422, {"code": "not_imported", "message": "Only imported logs take corrections."}) from exc
    if payload.food or payload.water:
        enqueue_nutrition_saving(session, user.id)
    if result.pop("held_back"):
        logger.warning("Nutrition changes held back reason=clock_ahead")
        raise HTTPException(422, {
            "code": CLOCK_AHEAD,
            "message": "This device's clock is ahead. Set the date and time automatically, then retry.",
        })
    return result


@router.get("/changes")
def get_changes(session: DbSession, user: CurrentUser, after: int = Query(0, ge=0),
                limit: int = Query(200, ge=1, le=500)) -> dict:
    return changes(session, user.id, after, limit)


def check_range(start: date, end: date) -> None:
    if not timedelta() <= end - start < timedelta(days=MAX_DAYS):
        raise HTTPException(422, f"Choose a range of 1 to {MAX_DAYS} days")


@router.get("/burned")
def get_burned(session: DbSession, user: CurrentUser, start: date, end: date) -> dict:
    check_range(start, end)
    today = local_date_for_profile(get_or_create_profile(session, user.id))
    return {"days": burned_days(session, user.id, start, end, today)}


@router.get("/days")
def get_days(session: DbSession, user: CurrentUser, start: date, end: date) -> dict:
    check_range(start, end)
    return {"days": nutrition_days(session, user.id, start, end)}
