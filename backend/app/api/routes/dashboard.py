from __future__ import annotations

from collections.abc import Iterable
from datetime import date, timedelta

from fastapi import APIRouter, Query
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.api.routes.metrics import DEFAULT_DASHBOARD_METRICS, dashboard_metric_summaries
from app.api.routes.workouts import workout_summary_payloads
from app.models import DailyScore, DailySummary, HealthConnection, StrainTarget, SyncCursor
from app.services.detail_metrics import SUMMARY_FIELDS, summaries_by_date
from app.services.detail_payloads import TARGET_FIELDS, attributes, score_payload
from app.services.detail_workouts import completed_workouts
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    local_week_start,
)
from app.services.scores import SCORE_VERSIONS, STRAIN_LOAD_VERSION


router = APIRouter(tags=["dashboard"])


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
        if score.algorithm_version == SCORE_VERSIONS.get(score.score_type)
    }
    return {score_type: scores.get(score_type) for score_type in SCORE_VERSIONS}


@router.get("/dashboard/today")
def dashboard_today(session: DbSession, user: CurrentUser) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    today = local_date_for_profile(profile)
    return _dashboard_snapshot(
        session, user.id, today, summaries_by_date(session, user.id, today, today).get(today)
    )


@router.get("/dashboard/bundle")
def dashboard_bundle(
    session: DbSession,
    user: CurrentUser,
    date: date | None = Query(default=None),
    workout_days: int = Query(default=30, ge=1, le=365),
    workout_limit: int = Query(default=3, ge=0, le=20),
    metrics_window_days: int = Query(default=30, ge=1, le=365),
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    day = date or local_date_for_profile(profile)
    reads, metric_summaries = dashboard_metric_summaries(
        session,
        user.id,
        DEFAULT_DASHBOARD_METRICS,
        day,
        metrics_window_days,
        matches_detail=True,
    )
    snapshot = _dashboard_snapshot(session, user.id, day, reads.summaries.get(day))
    recent_workouts = []
    if workout_limit:
        first_day = day - timedelta(days=workout_days - 1)
        recent = completed_workouts(session, user.id, first_day, day, limit=workout_limit)
        recent_workouts = workout_summary_payloads(session, profile, recent)
    accounts = session.scalars(
        select(HealthConnection)
        .where(HealthConnection.user_id == user.id)
        .order_by(HealthConnection.connected_at.desc())
    ).all()
    sync_status = _sync_status_payload(session, accounts)
    connections = [_connection_payload(account) for account in accounts]
    section_quality = {
        "snapshot": snapshot["data_quality"],
        "metrics": _overall_quality(
            summary["data_quality"] for summary in metric_summaries.values()
        ),
        "recent_workouts": "strong" if recent_workouts else "missing",
        "vo2_max": metric_summaries["vo2_max"]["data_quality"],
        "sync": _sync_quality(sync_status, connections),
    }
    return {
        "user_id": user.id,
        "date": day,
        "profile": attributes(
            profile,
            "user_id",
            "timezone",
            "date_of_birth",
            "birth_year",
            "sex",
            "height_cm",
            "weight_kg",
            "fitness_goal",
            "sleep_target_minutes",
        ),
        "connections": {"health_connections": connections},
        "sync_status": sync_status,
        "snapshot": snapshot,
        "metric_summaries": metric_summaries,
        "recent_workouts": recent_workouts,
        "vo2_max": metric_summaries["vo2_max"],
        "data_quality": {
            "overall": _overall_quality(section_quality.values()),
            "sections": section_quality,
        },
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


def _connection_payload(account: HealthConnection) -> dict[str, object]:
    return {
        "account_id": account.id,
        "provider": account.provider,
        "status": account.status.value,
        "external_user_id_present": bool(account.external_user_id),
        "external_legacy_user_id_present": bool(account.external_legacy_user_id),
        **attributes(account, "granted_scopes", "connected_at", "last_sync_at", "last_error"),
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


def _sync_quality(
    sync_status: list[dict[str, object]],
    connections: list[dict[str, object]],
) -> str:
    if all(connection["status"] != "connected" for connection in connections):
        return "missing"
    if not sync_status or any(item["status"] == "failed" for item in sync_status):
        return "weak"
    return "strong"


def _overall_quality(qualities: Iterable[object]) -> str:
    present = set(qualities)
    return next((quality for quality in ("strong", "weak") if quality in present), "missing")


@router.get("/summaries/daily")
def daily_summaries(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    summaries = session.scalars(
        select(DailySummary)
        .where(
            DailySummary.user_id == user.id,
            DailySummary.summary_date >= start,
            DailySummary.summary_date <= end,
        )
        .order_by(DailySummary.summary_date)
    ).all()
    return [_summary_payload(summary) for summary in summaries]
