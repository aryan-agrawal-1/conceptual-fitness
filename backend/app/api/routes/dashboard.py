from __future__ import annotations

from datetime import date, timedelta

from fastapi import APIRouter, Query
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.api.routes.metrics import dashboard_metric_summaries
from app.api.routes.workouts import workout_summary_payloads
from app.models import DailyScore, DailySummary, HealthConnection, StrainTarget, SyncCursor
from app.services.detail_metrics import SUMMARY_FIELDS
from app.services.detail_payloads import TARGET_FIELDS, attributes, score_payload
from app.services.detail_workouts import completed_workouts
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    local_week_start,
)
from app.services.scores import SCORE_VERSIONS, STRAIN_LOAD_VERSION


router = APIRouter(tags=["dashboard"])

BUNDLE_DAYS = 30
RECENT_WORKOUTS = 3


def _summary_payload(summary: DailySummary) -> dict[str, object]:
    return {"date": summary.summary_date, **attributes(summary, *SUMMARY_FIELDS)}


def _scores_for_day(session: DbSession, user_id: str, day: date) -> dict[str, object]:
    scores = {
        score.score_type: score_payload(score)
        for score in session.scalars(
            select(DailyScore).where(
                DailyScore.user_id == user_id,
                DailyScore.score_date == day,
                DailyScore.algorithm_version.in_(SCORE_VERSIONS.values()),
            )
        )
    }
    return {score_type: scores.get(score_type) for score_type in SCORE_VERSIONS}


@router.get("/dashboard/bundle")
def dashboard_bundle(
    session: DbSession,
    user: CurrentUser,
    date: date | None = Query(default=None),
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    day = date or local_date_for_profile(profile)
    reads, metric_summaries = dashboard_metric_summaries(session, user.id, day, BUNDLE_DAYS)
    snapshot = _dashboard_snapshot(session, user.id, day, reads.summaries.get(day))
    recent = completed_workouts(
        session, user.id, day - timedelta(days=BUNDLE_DAYS - 1), day, limit=RECENT_WORKOUTS
    )
    accounts = session.scalars(
        select(HealthConnection)
        .where(HealthConnection.user_id == user.id)
        .order_by(HealthConnection.connected_at.desc())
    ).all()
    sync_status = _sync_status_payload(session, accounts)
    connections = [attributes(account, "last_sync_at") for account in accounts]
    return {
        "connections": {"health_connections": connections},
        "sync_status": sync_status,
        "snapshot": snapshot,
        "metric_summaries": metric_summaries,
        "recent_workouts": workout_summary_payloads(session, profile, recent),
        "vo2_max": metric_summaries["vo2_max"],
    }


def _dashboard_snapshot(
    session: DbSession,
    user_id: str,
    day: date,
    summary: DailySummary | None,
) -> dict[str, object]:
    target = session.scalar(
        select(StrainTarget).where(
            StrainTarget.user_id == user_id,
            StrainTarget.week_start_date == local_week_start(day),
            StrainTarget.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )
    return {
        "user_id": user_id,
        "date": day,
        "data_quality": summary.data_quality if summary else "missing",
        "metrics": _summary_payload(summary) if summary else None,
        "scores": _scores_for_day(session, user_id, day),
        "strain_target": attributes(target, "week_start_date", *TARGET_FIELDS) if target else None,
    }


def _sync_status_payload(
    session: DbSession, accounts: list[HealthConnection]
) -> list[dict[str, object]]:
    if not accounts:
        return []
    cursors = session.scalars(
        select(SyncCursor)
        .where(SyncCursor.connection_id.in_([account.id for account in accounts]))
        .order_by(SyncCursor.updated_at.desc())
    ).all()
    return [
        {
            "connection_id": cursor.connection_id,
            "data_type": cursor.data_type,
            "status": cursor.status.value,
            **attributes(
                cursor, "last_successful_start", "last_successful_end", "last_error", "updated_at"
            ),
        }
        for cursor in cursors
    ]
