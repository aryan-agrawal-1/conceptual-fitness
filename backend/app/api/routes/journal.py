from __future__ import annotations

import logging

from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.routing import APIRoute

from app.api.deps import CurrentUser, DbSession
from app.db.sealed_json import JournalTextUnavailable
from app.journal import JournalCatalogue
from app.models import JournalState
from app.services.journal_catalogue import CATALOGUES
from app.tasks.behaviour_analysis import enqueue_analysis_after_changes
from app.services.journal_storage import (
    CLOCK_AHEAD, JournalAccountUnavailable, JournalSync, apply_sync, changes,
)


logger = logging.getLogger(__name__)
class JournalRoute(APIRoute):
    def get_route_handler(self):
        handler = super().get_route_handler()

        async def safe_handler(request: Request):
            try:
                return await handler(request)
            except RequestValidationError as exc:
                logger.warning("Journal request rejected reason=invalid_schema")
                # FastAPI's default validation response echoes rejected health values.
                raise HTTPException(422, "Invalid journal request") from exc
            except JournalAccountUnavailable:
                raise HTTPException(401, "Account is unavailable") from None
            except JournalTextUnavailable:
                logger.error("Journal request failed reason=note_text_unavailable")
                raise HTTPException(503, "Journal sync is unavailable. Retry your saved changes.") from None

        return safe_handler


router = APIRouter(prefix="/journal", tags=["journal"], route_class=JournalRoute)


@router.get("/catalogue", response_model=JournalCatalogue)
def get_catalogue(user: CurrentUser, version: int = Query(default=1, ge=1)) -> JournalCatalogue:
    catalogue = CATALOGUES.get(version)
    if catalogue is None:
        logger.warning("Journal catalogue unavailable reason=unsupported_version")
        raise HTTPException(status_code=404, detail="Journal catalogue version is unavailable")
    return catalogue


@router.post("/sync")
def synchronize(payload: JournalSync, session: DbSession, user: CurrentUser) -> dict:
    try:
        state = session.get(JournalState, user.id)
        before = state.analysis_revision if state else 0
        result = apply_sync(session, user.id, payload)
        if result["analysis_revision"] != before:
            enqueue_analysis_after_changes(user.id, result["analysis_revision"])
    except JournalAccountUnavailable:
        raise
    except ValueError as exc:
        logger.warning("Journal sync rejected reason=invalid_contract")
        raise HTTPException(422, "Journal changes could not be accepted. Check category access and answers.") from exc
    except Exception:
        logger.error("Journal sync failed reason=storage_failure")
        raise HTTPException(503, "Journal sync is unavailable. Retry your saved changes.") from None
    if result.pop("held_back"):
        logger.warning("Journal changes held back reason=clock_ahead")
        raise HTTPException(422, {
            "code": CLOCK_AHEAD,
            "message": "This device's clock is ahead. Set the date and time automatically, then retry.",
        })
    return result


@router.get("/changes")
def get_changes(session: DbSession, user: CurrentUser, after: int = Query(0, ge=0),
                limit: int = Query(200, ge=1, le=500)) -> dict:
    return changes(session, user.id, after, limit)
