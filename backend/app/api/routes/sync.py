from __future__ import annotations

import asyncio

from collections import Counter
from datetime import UTC, date, timedelta

from fastapi import APIRouter, HTTPException, Query
from sqlalchemy import func, select, union_all

from app.api.deps import CurrentUser, DbSession
from app.core.security import utcnow
from app.google_health.data_types import DATA_TYPE_SPECS, MVP_SYNC_DATA_TYPES
from app.models import (
    DailyScore, ConnectionStatus, HealthConnection, HistoricalBackfill, SyncCursor,
    MetricDailyRollup, MetricSample, MetricInterval, SleepSession, Workout,
)
from app.services.sync import (
    SYNC_LEASE,
    SyncAlreadyRunningError,
    SyncResult,
    account_has_running_sync,
    is_account_sync_fresh,
    permitted_data_types,
    prepare_historical_backfill,
    sync_google_health_range,
    sync_window_from_cursors,
)
from app.services.google_access import GOOGLE_ACCESS_ENDED, GoogleAccessEndedError
from app.services.oauth import GOOGLE_HEALTH_PROVIDER
from app.tasks.sync import enqueue_historical_backfill
from app.services.health_dates import get_or_create_profile, local_date_for_profile


router = APIRouter(prefix="/sync", tags=["sync"])


@router.get("/current/status")
def current_sync_status(session: DbSession, user: CurrentUser) -> dict[str, object]:
    account = _current_connected_account(session, user.id)
    return _current_status_payload(session, account, _account_cursors(session, account.id))


@router.post("/current")
def current_sync(session: DbSession, user: CurrentUser) -> dict[str, object]:
    account = _current_connected_account(session, user.id)
    _require_google_connection(account)
    cursors = _account_cursors(session, account.id)
    failed_types = tuple(cursor.data_type for cursor in cursors if _is_required_failure(cursor))
    fresh = is_account_sync_fresh(session, account)
    if account_has_running_sync(account):
        return {**_current_status_payload(session, account, cursors), "status": "already_running"}
    if fresh and not failed_types:
        return {**_current_status_payload(session, account, cursors), "status": "skipped_fresh"}

    requested_types = failed_types if fresh else permitted_data_types(account)
    window = sync_window_from_cursors(
        session,
        account=account,
        data_types=requested_types,
    )
    try:
        result = asyncio.run(sync_google_health_range(
            session,
            account=account,
            start=window.start,
            end=window.end,
            data_types=requested_types,
        ))
    except SyncAlreadyRunningError:
        session.refresh(account)
        return {**_current_status_payload(session, account, cursors), "status": "already_running"}
    except GoogleAccessEndedError as exc:
        raise _access_ended() from exc
    except Exception as exc:
        raise HTTPException(status_code=502, detail="Health data refresh failed") from exc
    session.refresh(account)
    if result.data_types and not _historical_backfills(session, account.id):
        enqueue_historical_backfill(account.id)
    return {
        **_current_status_payload(session, account, _account_cursors(session, account.id)),
        "status": "synced",
    }


@router.post("/current/historical-backfill/retry")
def retry_current_historical_backfill(
    session: DbSession,
    user: CurrentUser,
    data_type: str | None = Query(default=None),
) -> dict[str, object]:
    account = _current_connected_account(session, user.id)
    _require_google_connection(account)
    if data_type is not None and data_type not in MVP_SYNC_DATA_TYPES:
        raise HTTPException(status_code=422, detail="Unknown historical source")
    rows = _historical_backfills(session, account.id)
    if data_type is not None:
        rows = [row for row in rows if row.data_type == data_type]
    progress = _historical_backfill_payload(rows)
    if progress is not None and progress["status"] in {"running", "complete"}:
        return {"status": progress["status"], "account_id": account.id}
    requested_type = () if data_type is None else (data_type,)
    if not enqueue_historical_backfill(account.id, *requested_type):
        raise HTTPException(status_code=503, detail="Historical backfill could not be queued")
    return {"status": "queued", "account_id": account.id}


@router.post("/manual")
async def manual_sync(
    session: DbSession,
    user: CurrentUser,
    account_id: str = Query(...),
    start: date | None = Query(default=None),
    end: date | None = Query(default=None),
    data_type: list[str] | None = Query(default=None),
) -> dict[str, object]:
    account = session.get(HealthConnection, account_id)
    if account is None or account.user_id != user.id:
        raise HTTPException(status_code=404, detail="Google account not found")
    _require_google_connection(account)
    requested_types = tuple(data_type or permitted_data_types(account))
    if start is None and end is None:
        window = sync_window_from_cursors(
            session,
            account=account,
            data_types=requested_types,
        )
        start_date = window.start
        end_date = window.end
    else:
        today = local_date_for_profile(get_or_create_profile(session, user.id))
        start_date = start or today - timedelta(days=1)
        end_date = end or today
    try:
        result = await sync_google_health_range(
            session,
            account=account,
            start=start_date,
            end=end_date,
            data_types=requested_types,
        )
    except GoogleAccessEndedError as exc:
        raise _access_ended() from exc
    except Exception as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc
    return {"connection_id": result.connection_id, **_result_payload(result)}


@router.get("/status")
def sync_status(
    session: DbSession,
    user: CurrentUser,
    account_id: str | None = Query(default=None),
) -> list[dict[str, object]]:
    statement = (
        select(SyncCursor)
        .join(HealthConnection, HealthConnection.id == SyncCursor.connection_id)
        .where(HealthConnection.user_id == user.id)
    )
    if account_id:
        statement = statement.where(SyncCursor.connection_id == account_id)
    cursors = session.scalars(statement.order_by(SyncCursor.updated_at.desc())).all()
    return [_cursor_payload(cursor) for cursor in cursors]


def _cursor_payload(cursor: SyncCursor) -> dict[str, object]:
    return {
        "connection_id": cursor.connection_id,
        "data_type": cursor.data_type,
        "status": cursor.status.value,
        "last_successful_start": cursor.last_successful_start,
        "last_successful_end": cursor.last_successful_end,
        "last_error": cursor.last_error,
        "updated_at": cursor.updated_at,
    }


def _result_payload(result: SyncResult) -> dict[str, object]:
    return {
        "start": result.start,
        "end": result.end,
        "records_seen": result.records_seen,
        "records_stored": result.records_stored,
        "data_types": result.data_types,
    }


def _is_required_failure(cursor: SyncCursor) -> bool:
    spec = DATA_TYPE_SPECS.get(cursor.data_type)
    return cursor.status.value == "failed" and spec is not None and spec.fail_sync_on_error


def _require_google_connection(account: HealthConnection) -> None:
    if account.provider != GOOGLE_HEALTH_PROVIDER:
        raise HTTPException(status_code=409, detail={"code": "device_upload_connection"})
    if account.status == ConnectionStatus.errored:
        raise _access_ended()


def _access_ended() -> HTTPException:
    return HTTPException(status_code=409, detail={"code": GOOGLE_ACCESS_ENDED})


def _current_connected_account(session: DbSession, user_id: str) -> HealthConnection:
    account = session.scalar(
        select(HealthConnection)
        .where(
            HealthConnection.user_id == user_id,
            HealthConnection.status != ConnectionStatus.disconnected,
        )
        .order_by(HealthConnection.connected_at.desc())
    )
    if account is None:
        raise HTTPException(status_code=404, detail="Connected Google Health account not found")
    return account


def _account_cursors(session: DbSession, account_id: str) -> list[SyncCursor]:
    return session.scalars(
        select(SyncCursor)
        .where(SyncCursor.connection_id == account_id)
        .order_by(SyncCursor.updated_at.desc())
    ).all()


def _current_status_payload(
    session: DbSession,
    account: HealthConnection,
    cursors: list[SyncCursor],
) -> dict[str, object]:
    backfills = _historical_backfills(session, account.id)
    if backfills and any(
        cursor.last_successful_start is not None
        and cursor.last_successful_start <= backfills[0].range_start
        and cursor.last_successful_end is not None
        and cursor.last_successful_end >= backfills[0].range_end
        for cursor in cursors
    ):
        backfills = prepare_historical_backfill(session, account=account)
    historical_backfill = _historical_backfill_payload(backfills)
    today = local_date_for_profile(get_or_create_profile(session, account.user_id))
    if historical_backfill is not None and all(
        row.status.value not in {"succeeded", "running"}
        and row.last_error in {None, "QueueUnavailable"}
        and row.last_successful_start is None
        and row.completed_at is None and row.last_page_token is None
        for row in backfills
    ):
        dates = union_all(*[
            select(model.civil_date.label("day")).where(model.user_id == account.user_id)
            for model in (MetricDailyRollup, MetricSample, MetricInterval, SleepSession, Workout)
        ]).subquery()
        first, last = session.execute(select(func.min(dates.c.day), func.max(dates.c.day))).one()
        if first is not None and first < historical_backfill["range_end"] - timedelta(days=13):
            historical_backfill.update(
                coverage_state="untracked", stored_from=first, stored_through=last,
            )
    return {
        "account_id": account.id,
        "google_access_ended": account.status == ConnectionStatus.errored,
        "is_running": account_has_running_sync(account),
        "is_fresh": is_account_sync_fresh(session, account),
        "has_failure": account.last_error is not None or any(map(_is_required_failure, cursors)),
        "last_sync_at": account.last_sync_at,
        "historical_backfill": historical_backfill,
        "current_scores_available": session.scalar(select(DailyScore.id).where(
            DailyScore.user_id == account.user_id,
            DailyScore.score_date >= today - timedelta(days=1),
            DailyScore.score_date <= today,
            DailyScore.value.is_not(None),
        ).limit(1)) is not None,
        "cursors": [{"status": cursor.status.value} for cursor in cursors],
    }


def _historical_backfills(session: DbSession, account_id: str) -> list[HistoricalBackfill]:
    return session.scalars(
        select(HistoricalBackfill)
        .where(HistoricalBackfill.connection_id == account_id)
        .order_by(HistoricalBackfill.range_end.desc(), HistoricalBackfill.data_type)
    ).all()


def _historical_backfill_payload(rows: list[HistoricalBackfill]) -> dict[str, object] | None:
    if not rows:
        return None
    latest_by_type: dict[str, HistoricalBackfill] = {}
    for row in rows:
        latest_by_type.setdefault(row.data_type, row)
    latest = list(latest_by_type.values())
    latest_end = rows[0].range_end
    source_statuses = {
        row.id: "failed" if row.status.value in {"pending", "running"}
        and row.updated_at.replace(tzinfo=row.updated_at.tzinfo or UTC) < utcnow() - SYNC_LEASE
        else row.status.value
        for row in latest
    }
    counts = Counter(source_statuses.values())
    completed = counts["succeeded"]
    running = counts["pending"] or counts["running"]
    return {
        "range_start": min(row.range_start for row in latest),
        "range_end": latest_end,
        "completed_sources": completed,
        "total_sources": len(latest),
        "status": "running" if running else "failed" if counts["failed"] else "complete",
        "checkpoint_at": max((row.completed_at for row in latest if row.completed_at), default=None),
        "sources": [
            {
                "data_type": row.data_type,
                "status": source_statuses[row.id],
                "last_error": row.last_error,
                "coverage_start": row.range_start if row.last_successful_start else None,
                "coverage_end": row.last_successful_end,
                "page_in_progress": row.last_page_token is not None,
            }
            for row in latest
        ],
    }
