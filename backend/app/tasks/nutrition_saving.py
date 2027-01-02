from __future__ import annotations

import asyncio
import logging

from sqlalchemy.orm import Session

from app.db.session import SessionLocal
from app.google_health.client import GoogleHealthAPIError
from app.models import HealthConnection
from app.services.google_access import GoogleAccessEndedError
from app.services.nutrition_saving import has_waiting_nutrition, save_waiting_nutrition
from app.services.oauth import GOOGLE_HEALTH_PROVIDER, latest_health_connection
from app.tasks.celery_app import celery_app

logger = logging.getLogger(__name__)


def enqueue_nutrition_saving(session: Session, user_id: str) -> None:
    """Anything that cannot be queued now is picked up by the hourly sync."""
    connection = latest_health_connection(session, user_id)
    if connection is None or connection.provider != GOOGLE_HEALTH_PROVIDER:
        return
    if not has_waiting_nutrition(session, connection):
        return
    try:
        save_nutrition.delay(connection.id)
    except Exception as exc:
        logger.warning("Nutrition saving could not be queued (%s)", type(exc).__name__)


@celery_app.task(name="app.tasks.nutrition_saving.save_nutrition")
def save_nutrition(connection_id: str) -> dict[str, object]:
    with SessionLocal() as session:
        connection = session.get(HealthConnection, connection_id)
        if connection is None:
            return {"status": "missing_connection"}
        try:
            saved = asyncio.run(save_waiting_nutrition(session, connection))
        except (GoogleHealthAPIError, GoogleAccessEndedError) as exc:
            logger.warning(
                "Nutrition saving stopped (%s status=%s)", type(exc).__name__, getattr(exc, "status_code", None)
            )
            return {"status": "waiting"}
    return {"status": "ok", "saved": saved}
