from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import date, datetime, timedelta

from sqlalchemy import or_, select, update
from sqlalchemy.orm import Session

from app.core.config import get_settings
from app.core.security import aware, decrypt_secret, utcnow
from app.google_health.client import GoogleHealthClient
from app.google_health.data_types import DATA_TYPE_SPECS, MVP_SYNC_DATA_TYPES
from app.models import (
    ConnectionStatus,
    HealthConnection,
    HistoricalBackfill,
    SyncCursor,
    SyncStatus,
    User,
)
from app.services.scores import rebuild_derived_scores
from app.services.source_sync import (
    SourceSync,
    TypeSyncBounds,
    account_timezone,
)
from app.services.summaries import rebuild_daily_summaries


logger = logging.getLogger(__name__)

INITIAL_BACKFILL_DAYS = 14
HISTORICAL_BACKFILL_DAYS = 90
SYNC_LEASE = timedelta(hours=1)
SYNC_OVERLAP = timedelta(days=1)


class SyncAlreadyRunningError(RuntimeError):
    pass


def is_account_sync_fresh(session: Session, account: HealthConnection) -> bool:
    if account.sync_started_at is not None or account.last_sync_at is None or account.last_error:
        return False
    today = _local_today(session, account)
    cursors = session.scalars(select(SyncCursor).where(SyncCursor.connection_id == account.id))
    if any(
        DATA_TYPE_SPECS[cursor.data_type].fail_sync_on_error
        and cursor.last_successful_end is not None
        and cursor.last_successful_end < today
        for cursor in cursors if cursor.data_type in DATA_TYPE_SPECS
    ):
        return False
    freshness = timedelta(minutes=get_settings().google_health_sync_freshness_minutes)
    return utcnow() - aware(account.last_sync_at) < freshness


def account_has_running_sync(account: HealthConnection) -> bool:
    return (
        account.sync_started_at is not None
        and aware(account.sync_started_at) > utcnow() - SYNC_LEASE
    )


def account_is_available_for_sync(session: Session, account: HealthConnection) -> bool:
    return session.scalar(
        select(User.id).where(
            User.id == account.user_id,
            User.deletion_scheduled_for.is_(None),
        )
    ) is not None


@dataclass
class SyncResult:
    connection_id: str
    start: date
    end: date
    records_seen: int
    records_stored: int
    data_types: list[str]


@dataclass(frozen=True)
class SyncWindow:
    start: date
    end: date


def permitted_data_types(
    account: HealthConnection, data_types: tuple[str, ...] | None = None
) -> tuple[str, ...]:
    """Leaves out types whose permission was added after the account was connected, or was declined."""
    return tuple(
        data_type
        for data_type in data_types or MVP_SYNC_DATA_TYPES
        if DATA_TYPE_SPECS[data_type].optional_scope in {None, *account.granted_scopes}
    )


def sync_window_from_cursors(
    session: Session,
    *,
    account: HealthConnection,
    data_types: tuple[str, ...] | None = None,
    today: date | None = None,
) -> SyncWindow:
    data_types = permitted_data_types(account, data_types)
    end = today or _local_today(session, account)
    initial_start = end - timedelta(days=INITIAL_BACKFILL_DAYS - 1)
    cursors = session.scalars(
        select(SyncCursor).where(
            SyncCursor.connection_id == account.id,
            SyncCursor.data_type.in_(data_types),
        )
    ).all()
    resume_dates = [
        resume_date for cursor in cursors if (resume_date := _resume_date(cursor)) is not None
    ]
    if not resume_dates:
        return SyncWindow(start=initial_start, end=end)

    start = min(resume_dates)
    if not {cursor.data_type for cursor in cursors}.issuperset(data_types):
        start = min(start, initial_start)
    return SyncWindow(start=start, end=end)


def _local_today(session: Session, account: HealthConnection) -> date:
    return utcnow().astimezone(account_timezone(session, account)).date()


def _resume_date(cursor: SyncCursor) -> date | None:
    # A saved page token means the range was only partly read, so it has to start again.
    if cursor.last_page_token and cursor.last_successful_start is not None:
        return cursor.last_successful_start
    if cursor.last_successful_end is None:
        return None
    return cursor.last_successful_end - SYNC_OVERLAP


async def sync_google_health_range(
    session: Session,
    *,
    account: HealthConnection,
    start: date,
    end: date,
    data_types: tuple[str, ...] | None = None,
    client: GoogleHealthClient | None = None,
    now: datetime | None = None,
    historical_cursor: HistoricalBackfill | None = None,
) -> SyncResult:
    if historical_cursor is None:
        started_at = utcnow()
        claimed = session.execute(
            update(HealthConnection).where(
                HealthConnection.id == account.id,
                or_(HealthConnection.sync_started_at.is_(None),
                    HealthConnection.sync_started_at < started_at - SYNC_LEASE),
            ).values(sync_started_at=started_at)
        ).rowcount
        session.commit()
        if not claimed:
            raise SyncAlreadyRunningError("A current sync is already running")
        session.refresh(account)
    try:
        if account.encrypted_refresh_token is None:
            raise RuntimeError("Google account does not have a refresh token")
        if account.status != ConnectionStatus.connected or not account_is_available_for_sync(session, account):
            raise RuntimeError("Google account is not connected")

        google_client = client or GoogleHealthClient()
        token_payload = await google_client.refresh_access_token(decrypt_secret(account.encrypted_refresh_token))
        access_token = token_payload["access_token"]
        account.last_token_refresh_at = utcnow()
        account.last_error = None
        session.commit()

        records_seen = 0
        records_stored = 0
        successful_types: list[str] = []
        sync_now = now or utcnow()

        for data_type in permitted_data_types(account, data_types):
            if not account_is_available_for_sync(session, account):
                raise RuntimeError("Google account is not connected")
            spec = DATA_TYPE_SPECS[data_type]
            cursor = historical_cursor or _get_or_create_cursor(session, account.id, data_type)
            source = SourceSync(
                session=session,
                account=account,
                client=google_client,
                access_token=access_token,
                spec=spec,
                cursor=cursor,
                bounds=TypeSyncBounds(
                    start=start if historical_cursor else min(start, end - timedelta(days=spec.recheck_days)),
                    end=end,
                ),
                resume_running=cursor.status == SyncStatus.running or historical_cursor is not None,
            )
            source.align_bounds_to_cursor(sync_now)
            cursor.status = SyncStatus.running
            cursor.last_error = None
            session.commit()
            try:
                await source.run()
                records_seen += source.records_seen
                records_stored += source.records_stored
                cursor.status = SyncStatus.running if historical_cursor is not None else SyncStatus.succeeded
                source.complete_cursor()
                successful_types.append(data_type)
                session.commit()
            except Exception as exc:
                session.rollback()
                cursor = historical_cursor or _get_or_create_cursor(session, account.id, data_type)
                cursor.status = SyncStatus.failed
                cursor.last_error = type(exc).__name__ if historical_cursor is not None else str(exc)
                logger.warning("Sync source failed: %s (%s)", data_type, type(exc).__name__)
                session.commit()

        if historical_cursor is not None and not successful_types:
            raise RuntimeError("Historical source import failed")

        rebuild_daily_summaries(session, user_id=account.user_id, start=start, end=end)
        rebuild_derived_scores(session, user_id=account.user_id, start=start, end=end, include_dependents=True)
        if historical_cursor is not None:
            historical_cursor.status = SyncStatus.succeeded
            historical_cursor.completed_at = utcnow()
        if historical_cursor is None and any(
            DATA_TYPE_SPECS[data_type].fail_sync_on_error for data_type in successful_types
        ):
            account.last_sync_at = utcnow()
        if not account_is_available_for_sync(session, account):
            raise RuntimeError("Google account is not connected")
        account.last_error = None
        session.commit()
        if historical_cursor is not None:
            logger.info("Historical score checkpoint committed: %s", historical_cursor.data_type)
        return SyncResult(
            connection_id=account.id,
            start=start,
            end=end,
            records_seen=records_seen,
            records_stored=records_stored,
            data_types=successful_types,
        )
    except Exception as exc:
        session.rollback()
        if historical_cursor is None:
            account.last_error = type(exc).__name__
            session.commit()
        logger.warning("Sync failed (%s)", type(exc).__name__)
        raise
    finally:
        if historical_cursor is None:
            session.rollback()
            account.sync_started_at = None
            session.commit()


def prepare_historical_backfill(
    session: Session, *, account: HealthConnection
) -> list[HistoricalBackfill]:
    existing: dict[str, HistoricalBackfill] = {}
    for row in session.scalars(
        select(HistoricalBackfill)
        .where(HistoricalBackfill.connection_id == account.id)
        .order_by(HistoricalBackfill.range_end)
    ):
        existing[row.data_type] = row
    today = _local_today(session, account)
    cursors = {cursor.data_type: cursor for cursor in session.scalars(
        select(SyncCursor).where(SyncCursor.connection_id == account.id)
    )}
    rows: list[HistoricalBackfill] = []
    for data_type in permitted_data_types(account):
        row = existing.get(data_type)
        if row is None:
            row = HistoricalBackfill(
                connection_id=account.id,
                data_type=data_type,
                range_start=today - timedelta(days=HISTORICAL_BACKFILL_DAYS - 1),
                range_end=today,
            )
            session.add(row)
        cursor = cursors.get(data_type)
        if (
            row.status != SyncStatus.succeeded and row.last_successful_start is None
            and account.sync_started_at is None and account.last_sync_at is not None
            and cursor is not None and cursor.status == SyncStatus.succeeded
            and cursor.last_page_token is None
            and cursor.last_successful_start is not None
            and cursor.last_successful_start <= row.range_start
            and cursor.last_successful_end is not None and cursor.last_successful_end >= row.range_end
        ):
            row.status = SyncStatus.succeeded
            row.last_successful_start = row.range_start
            row.last_successful_end = row.range_end
            row.completed_at = account.last_sync_at
            row.last_error = None
        rows.append(row)
    session.commit()
    return rows


async def run_historical_backfill(
    session: Session,
    *,
    account: HealthConnection,
    client: GoogleHealthClient | None = None,
    data_type: str | None = None,
) -> list[HistoricalBackfill]:
    rows = prepare_historical_backfill(session, account=account)
    if data_type is not None:
        rows = [row for row in rows if row.data_type == data_type]
    for row in rows:
        session.refresh(row)
        data_type = row.data_type
        if row.status == SyncStatus.succeeded:
            continue
        if row.status == SyncStatus.running and aware(row.updated_at) > utcnow() - SYNC_LEASE:
            continue
        claimed = session.execute(
            update(HistoricalBackfill).where(
                HistoricalBackfill.id == row.id,
                HistoricalBackfill.updated_at == row.updated_at,
                HistoricalBackfill.status != SyncStatus.succeeded,
            ).values(status=SyncStatus.running, last_error=None, updated_at=utcnow())
        ).rowcount
        session.commit()
        if not claimed:
            session.refresh(row)
            continue
        try:
            await sync_google_health_range(
                session,
                account=account,
                start=row.range_start,
                end=row.range_end,
                data_types=(data_type,),
                client=client,
                historical_cursor=row,
            )
        except Exception as exc:
            session.rollback()
            row.status = SyncStatus.failed
            row.last_error = type(exc).__name__
            logger.warning("Historical source failed: %s (%s)", data_type, type(exc).__name__)
        session.commit()
    return rows


def _get_or_create_cursor(session: Session, connection_id: str, data_type: str) -> SyncCursor:
    cursor = session.scalar(
        select(SyncCursor).where(
            SyncCursor.connection_id == connection_id,
            SyncCursor.data_type == data_type,
        )
    )
    if cursor:
        return cursor
    cursor = SyncCursor(connection_id=connection_id, data_type=data_type)
    session.add(cursor)
    session.flush()
    return cursor
