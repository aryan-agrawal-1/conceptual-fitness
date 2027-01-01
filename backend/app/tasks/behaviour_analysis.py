from __future__ import annotations

import logging

from sqlalchemy import select

from app.db.session import SessionLocal
from app.models import JournalState, User
from app.services.behaviour_analysis import needs_run, run_analysis, wait_for_turn
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.tasks.celery_app import celery_app


logger = logging.getLogger(__name__)

SECONDS_AFTER_LAST_CHANGE = 20


def enqueue_behaviour_analysis(user_id: str, trigger: str) -> bool:
    try:
        run_behaviour_analysis.delay(user_id, trigger)
        return True
    except Exception:
        logger.warning("Behaviour analysis enqueue failed trigger=%s", trigger)
        return False


def enqueue_analysis_after_changes(user_id: str, revision: int) -> bool:
    """Queues one analysis per journal change. Only the one for the last change runs."""
    try:
        run_behaviour_analysis.apply_async(
            (user_id, "edit", revision), countdown=SECONDS_AFTER_LAST_CHANGE,
        )
        return True
    except Exception:
        logger.warning("Behaviour analysis enqueue failed trigger=edit")
        return False


@celery_app.task(name="app.tasks.behaviour_analysis.run_behaviour_analysis")
def run_behaviour_analysis(user_id: str, trigger: str, revision: int | None = None) -> str | None:
    with SessionLocal() as session:
        account = session.get(User, user_id)
        if account is None or account.deletion_scheduled_for is not None:
            return None
        wait_for_turn(session, user_id)
        state = session.get(JournalState, user_id)
        if revision is not None and state is not None and state.analysis_revision != revision:
            return None
        if needs_run(session, user_id, local_date_for_profile(get_or_create_profile(session, user_id))) is None:
            return None
        return run_analysis(session, user_id, trigger=trigger).id


@celery_app.task(name="app.tasks.behaviour_analysis.refresh_due_analyses")
def refresh_due_analyses() -> int:
    queued = 0
    with SessionLocal() as session:
        user_ids = session.scalars(select(JournalState.user_id).join(
            User, User.id == JournalState.user_id,
        ).where(User.deletion_scheduled_for.is_(None))).all()
        for user_id in user_ids:
            today = local_date_for_profile(get_or_create_profile(session, user_id))
            trigger = needs_run(session, user_id, today)
            if trigger and enqueue_behaviour_analysis(user_id, trigger):
                queued += 1
    return queued
