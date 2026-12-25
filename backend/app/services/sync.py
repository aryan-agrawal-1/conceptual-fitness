from __future__ import annotations

import logging

from dataclasses import dataclass, field
from datetime import UTC, date, datetime, timedelta
from time import perf_counter

from sqlalchemy import or_, select, update
from sqlalchemy.orm import Session

from app.core.config import get_settings
from app.core.security import decrypt_secret, utcnow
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
    SyncProfileEntry,
    TypeSyncBounds,
    account_timezone,
    ensure_aware,
)
from app.services.summaries import rebuild_daily_summaries


logger = logging.getLogger(__name__)

INITIAL_BACKFILL_DAYS = 14
HISTORICAL_BACKFILL_DAYS = 90
SYNC_LEASE = timedelta(hours=1)
SYNC_OVERLAP = timedelta(days=1)


class SyncAlreadyRunningError(RuntimeError):
    pass


def sync_freshness_window() -> timedelta:
    return timedelta(minutes=get_settings().google_health_sync_freshness_minutes)


def is_account_sync_fresh(
    account: HealthConnection, *, now: datetime | None = None, session: Session | None = None
) -> bool:
    if account.sync_started_at is not None or account.last_sync_at is None or account.last_error:
        return False
    checked_at = now or utcnow()
    if session is not None:
        today = checked_at.astimezone(account_timezone(session, account)).date()
        cursors = session.scalars(select(SyncCursor).where(
            SyncCursor.connection_id == account.id,
        )).all()
        if any(
            DATA_TYPE_SPECS[cursor.data_type].fail_sync_on_error
            and cursor.last_successful_end is not None
            and cursor.last_successful_end < today
            for cursor in cursors if cursor.data_type in DATA_TYPE_SPECS
        ):
            return False
    last_sync_at = ensure_aware(account.last_sync_at, UTC).astimezone(UTC)
    return checked_at.astimezone(UTC) - last_sync_at < sync_freshness_window()


def account_has_running_sync(session: Session, account: HealthConnection) -> bool:
    if account.sync_started_at is not None:
        return ensure_aware(account.sync_started_at, UTC) > utcnow() - SYNC_LEASE
    return (
        session.scalar(
            select(SyncCursor.id)
            .where(
                SyncCursor.connection_id == account.id,
                SyncCursor.status == SyncStatus.running,
                SyncCursor.updated_at > utcnow() - SYNC_LEASE,
            )
            .limit(1)
        )
        is not None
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


@dataclass
class SyncProfile:
    entries: dict[str, SyncProfileEntry] = field(default_factory=dict)
    summary_rebuild_seconds: float = 0.0
    score_rebuild_seconds: float = 0.0

    def as_dict(self) -> dict[str, object]:
        slowest_first = sorted(self.entries.values(), key=lambda item: item.seconds, reverse=True)
        return {
            "data_types": [entry.as_dict() for entry in slowest_first],
            "summary_rebuild_seconds": round(self.summary_rebuild_seconds, 3),
            "score_rebuild_seconds": round(self.score_rebuild_seconds, 3),
        }


@dataclass(frozen=True)
class SyncWindow:
    start: date
    end: date
    is_initial_backfill: bool


def sync_window_from_cursors(
    session: Session,
    *,
    account: HealthConnection,
    data_types: tuple[str, ...] = MVP_SYNC_DATA_TYPES,
    today: date | None = None,
) -> SyncWindow:
    if not data_types:
        raise ValueError("At least one data type is required to choose a sync window")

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
        return SyncWindow(start=initial_start, end=end, is_initial_backfill=True)

    start = min(resume_dates)
    has_new_type = not {cursor.data_type for cursor in cursors}.issuperset(data_types)
    if has_new_type:
        start = min(start, initial_start)
    return SyncWindow(start=start, end=end, is_initial_backfill=has_new_type)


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
    data_types: tuple[str, ...] = MVP_SYNC_DATA_TYPES,
    client: GoogleHealthClient | None = None,
    profile: SyncProfile | None = None,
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
        session.add(account)
        session.commit()

        profile = profile or SyncProfile()
        records_seen = 0
        records_stored = 0
        successful_types: list[str] = []
        sync_now = now or utcnow()

        for data_type in data_types:
            if not account_is_available_for_sync(session, account):
                raise RuntimeError("Google account is not connected")
            spec = DATA_TYPE_SPECS[data_type]
            type_started = perf_counter()
            cursor = historical_cursor or _get_or_create_cursor(session, account.id, data_type)
            source = SourceSync(
                session=session,
                account=account,
                client=google_client,
                access_token=access_token,
                spec=spec,
                cursor=cursor,
                bounds=TypeSyncBounds(start=start, end=end),
                resume_running=cursor.status == SyncStatus.running or historical_cursor is not None,
            )
            profile.entries[data_type] = source.profile
            source.align_bounds_to_cursor(sync_now)
            cursor.status = SyncStatus.running
            cursor.last_error = None
            session.add(cursor)
            session.commit()
            try:
                await source.run()
                records_seen += source.records_seen
                records_stored += source.records_stored
                source.profile.status = "succeeded"
                cursor.status = SyncStatus.running if historical_cursor is not None else SyncStatus.succeeded
                source.complete_cursor()
                successful_types.append(data_type)
                session.add(cursor)
                session.commit()
            except Exception as exc:
                session.rollback()
                cursor = historical_cursor or _get_or_create_cursor(session, account.id, data_type)
                source.profile.status = "failed"
                source.profile.error = str(exc)
                cursor.status = SyncStatus.failed
                cursor.last_error = type(exc).__name__ if historical_cursor is not None else str(exc)
                logger.warning("Sync source failed: %s (%s)", data_type, type(exc).__name__)
                session.add(cursor)
                session.commit()
            source.profile.seconds = perf_counter() - type_started

        if historical_cursor is not None and not successful_types:
            raise RuntimeError("Historical source import failed")

        rebuild_started = perf_counter()
        rebuild_daily_summaries(session, user_id=account.user_id, start=start, end=end)
        profile.summary_rebuild_seconds = perf_counter() - rebuild_started
        rebuild_started = perf_counter()
        rebuild_derived_scores(session, user_id=account.user_id, start=start, end=end, include_dependents=True)
        profile.score_rebuild_seconds = perf_counter() - rebuild_started
        if historical_cursor is not None:
            historical_cursor.status = SyncStatus.succeeded
            historical_cursor.completed_at = utcnow()
        if historical_cursor is None and any(
            DATA_TYPE_SPECS[data_type].fail_sync_on_error for data_type in successful_types
        ):
            account.last_sync_at = utcnow()
        if not account_is_available_for_sync(session, account):
            raise RuntimeError("Google account is not connected")
        account.status = ConnectionStatus.connected
        account.last_error = None
        session.add(account)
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
            session.add(account)
            session.commit()
        logger.warning("Sync failed (%s)", type(exc).__name__)
        raise
    finally:
        if historical_cursor is None:
            session.rollback()
            account.sync_started_at = None
            session.add(account)
            session.commit()


async def run_initial_backfill(
    session: Session,
    *,
    account: HealthConnection,
    client: GoogleHealthClient | None = None,
) -> SyncResult:
    window = sync_window_from_cursors(session, account=account)
    return await sync_google_health_range(
        session,
        account=account,
        start=window.start,
        end=window.end,
        client=client,
    )


def prepare_historical_backfill(
    session: Session, *, account: HealthConnection, today: date | None = None,
) -> list[HistoricalBackfill]:
    existing = None
    if today is None:
        existing = session.scalar(
            select(HistoricalBackfill)
            .where(HistoricalBackfill.connection_id == account.id)
            .order_by(HistoricalBackfill.range_end.desc())
            .limit(1)
        )
    end = existing.range_end if existing else today or _local_today(session, account)
    start = (
        existing.range_start
        if existing
        else end - timedelta(days=HISTORICAL_BACKFILL_DAYS - 1)
    )
    cursors = {cursor.data_type: cursor for cursor in session.scalars(
        select(SyncCursor).where(SyncCursor.connection_id == account.id)
    )}
    rows: list[HistoricalBackfill] = []
    for data_type in MVP_SYNC_DATA_TYPES:
        row = session.scalar(
            select(HistoricalBackfill).where(
                HistoricalBackfill.connection_id == account.id,
                HistoricalBackfill.data_type == data_type,
                HistoricalBackfill.range_start == start,
                HistoricalBackfill.range_end == end,
            )
        )
        if row is None:
            row = HistoricalBackfill(
                connection_id=account.id,
                data_type=data_type,
                range_start=start,
                range_end=end,
            )
            session.add(row)
        cursor = cursors.get(data_type)
        if (
            row.status != SyncStatus.succeeded and row.last_successful_start is None
            and account.sync_started_at is None and account.last_sync_at is not None
            and cursor is not None and cursor.status == SyncStatus.succeeded
            and cursor.last_page_token is None
            and cursor.last_successful_start is not None
            and cursor.last_successful_start <= start
            and cursor.last_successful_end is not None and cursor.last_successful_end >= end
        ):
            row.status = SyncStatus.succeeded
            row.last_successful_start = start
            row.last_successful_end = end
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
    today: date | None = None,
    data_type: str | None = None,
) -> list[HistoricalBackfill]:
    rows = prepare_historical_backfill(session, account=account, today=today)
    if data_type is not None:
        rows = [row for row in rows if row.data_type == data_type]
    for row in rows:
        session.refresh(row)
        data_type = row.data_type
        if row.status == SyncStatus.succeeded:
            continue
        if row.status == SyncStatus.running and ensure_aware(row.updated_at, UTC) > utcnow() - SYNC_LEASE:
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
            result = await sync_google_health_range(
                session,
                account=account,
                start=row.range_start,
                end=row.range_end,
                data_types=(data_type,),
                client=client,
                historical_cursor=row,
            )
            if data_type not in result.data_types:
                raise RuntimeError(row.last_error or "Data source did not complete")
            row.status = SyncStatus.succeeded
            row.completed_at = utcnow()
        except Exception as exc:
            session.rollback()
            row.status = SyncStatus.failed
            row.last_error = type(exc).__name__
            logger.warning("Historical source failed: %s (%s)", data_type, type(exc).__name__)
        session.add(row)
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
