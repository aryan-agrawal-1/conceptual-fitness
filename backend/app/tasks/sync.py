from __future__ import annotations

import asyncio
import logging
from datetime import date

from sqlalchemy import select

from app.core.security import aware, utcnow
from app.db.session import SessionLocal
from app.models import ConnectionStatus, HealthConnection, HistoricalBackfill, SyncStatus
from app.services.apple_health_mapping import rebuild_apple_health_derived
from app.services.metric_rollups import cleanup_high_volume_storage
from app.services.oauth import GOOGLE_HEALTH_PROVIDER
from app.services.scores import rebuild_derived_scores
from app.services.summaries import rebuild_daily_summaries
from app.services.sync import (
    SYNC_LEASE,
    account_has_running_sync,
    is_account_sync_fresh,
    prepare_historical_backfill,
    run_historical_backfill,
    sync_google_health_range,
    sync_window_from_cursors,
)
from app.tasks.celery_app import celery_app

logger = logging.getLogger(__name__)


def enqueue_initial_backfill(account_id: str) -> bool:
    try:
        initial_backfill.delay(account_id)
        return True
    except Exception as exc:
        logger.warning("Initial backfill could not be queued (%s)", type(exc).__name__)
        return False


def enqueue_score_rebuild(user_id: str, start: date, end: date) -> bool:
    try:
        rebuild_scores.delay(user_id, start.isoformat(), end.isoformat())
        return True
    except Exception as exc:
        logger.warning("Score rebuild could not be queued (%s)", type(exc).__name__)
        return False


def enqueue_historical_backfill(account_id: str, data_type: str | None = None) -> bool:
    with SessionLocal() as session:
        account = session.get(HealthConnection, account_id)
        if account is None:
            return False
        existing = session.scalar(select(HistoricalBackfill.id).where(
            HistoricalBackfill.connection_id == account_id,
        ).limit(1))
        rows = prepare_historical_backfill(session, account=account)
        if data_type is not None:
            rows = [row for row in rows if row.data_type == data_type]
        if existing and any(
            row.status in {SyncStatus.pending, SyncStatus.running}
            and aware(row.updated_at) > utcnow() - SYNC_LEASE
            for row in rows
        ):
            return True
        if all(row.status == SyncStatus.succeeded for row in rows):
            return True
        try:
            for row in rows:
                if row.status != SyncStatus.succeeded:
                    row.updated_at = utcnow()
                    row.status = SyncStatus.pending
                    row.last_error = None
            session.commit()
            requested_type = () if data_type is None else (data_type,)
            historical_backfill.delay(account_id, *requested_type)
            return True
        except Exception as exc:
            for row in rows:
                if row.status != SyncStatus.succeeded:
                    row.status = SyncStatus.failed
                    row.last_error = "QueueUnavailable"
            session.commit()
            logger.warning("Historical backfill could not be queued (%s)", type(exc).__name__)
            return False


@celery_app.task(name="app.tasks.sync.initial_backfill")
def initial_backfill(account_id: str) -> dict[str, object]:
    with SessionLocal() as session:
        account = session.get(HealthConnection, account_id)
        if account is None:
            return {"status": "missing_account", "account_id": account_id}
        window = sync_window_from_cursors(session, account=account)
        result = asyncio.run(
            sync_google_health_range(session, account=account, start=window.start, end=window.end)
        )
        backfills = asyncio.run(run_historical_backfill(session, account=account))
        cleanup_counts = cleanup_high_volume_storage(session, today=date.today())
        session.commit()
        return {
            "status": "ok",
            "account_id": account_id,
            "records_seen": result.records_seen,
            "records_stored": result.records_stored,
            "historical_succeeded": sum(row.status.value == "succeeded" for row in backfills),
            "historical_failed": sum(row.status.value == "failed" for row in backfills),
            "cleanup": cleanup_counts,
        }


@celery_app.task(name="app.tasks.sync.historical_backfill")
def historical_backfill(account_id: str, data_type: str | None = None) -> dict[str, object]:
    with SessionLocal() as session:
        account = session.get(HealthConnection, account_id)
        if account is None:
            return {"status": "missing_account", "account_id": account_id}
        rows = asyncio.run(run_historical_backfill(session, account=account, data_type=data_type))
        return {
            "status": "ok",
            "account_id": account_id,
            "succeeded": sum(row.status.value == "succeeded" for row in rows),
            "failed": sum(row.status.value == "failed" for row in rows),
        }


@celery_app.task(name="app.tasks.sync.rebuild_scores")
def rebuild_scores(user_id: str, start: str, end: str) -> dict[str, object]:
    first, last = date.fromisoformat(start), date.fromisoformat(end)
    with SessionLocal() as session:
        first, last = rebuild_apple_health_derived(session, user_id=user_id, start=first, end=last)
        rebuild_daily_summaries(session, user_id=user_id, start=first, end=last)
        result = rebuild_derived_scores(session, user_id=user_id, start=first, end=last, include_dependents=True)
        session.commit()
    return {"status": "ok", "scores_rebuilt": result.scores_rebuilt}


@celery_app.task(name="app.tasks.sync.sync_all_connected_accounts")
def sync_all_connected_accounts() -> dict[str, object]:
    synced: list[str] = []
    skipped: dict[str, str] = {}
    failed: dict[str, str] = {}
    ranges: dict[str, dict[str, object]] = {}
    with SessionLocal() as session:
        accounts = session.scalars(
            select(HealthConnection).where(
                HealthConnection.status == ConnectionStatus.connected,
                HealthConnection.provider == GOOGLE_HEALTH_PROVIDER,
            )
        ).all()
        for account in accounts:
            try:
                if is_account_sync_fresh(session, account):
                    skipped[account.id] = "fresh"
                    enqueue_historical_backfill(account.id)
                    continue
                if account_has_running_sync(account):
                    skipped[account.id] = "already_running"
                    continue
                window = sync_window_from_cursors(session, account=account)
                asyncio.run(
                    sync_google_health_range(
                        session,
                        account=account,
                        start=window.start,
                        end=window.end,
                    )
                )
                enqueue_historical_backfill(account.id)
                synced.append(account.id)
                ranges[account.id] = {
                    "start": window.start.isoformat(),
                    "end": window.end.isoformat(),
                }
            except Exception as exc:
                logger.error("Google Health sync failed for account %s: %s", account.id, type(exc).__name__)
                failed[account.id] = str(exc)
        cleanup_counts = cleanup_high_volume_storage(session, today=date.today())
        session.commit()
    return {
        "synced": synced,
        "skipped": skipped,
        "failed": failed,
        "ranges": ranges,
        "cleanup": cleanup_counts,
    }
