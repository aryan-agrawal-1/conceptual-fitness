from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import date, datetime, timedelta

from sqlalchemy import case, delete, func, select
from sqlalchemy.orm import Session

from app.core.security import aware, utcnow
from app.models import (
    ConnectionStatus,
    DeviceSyncProgress,
    HealthConnection,
    MetricDailyRollup,
    RawHealthRecord,
    SyncStatus,
    User,
)
from app.services.apple_health_mapping import (
    DELETED_SAMPLES,
    PRODUCT_TYPE,
    ROLLUP_DATA_TYPES,
    ROLLUP_MAPPINGS,
    WATCH_PRODUCT_PREFIX,
    rebuild_apple_health_derived,
)
from app.services.device_ingestion import APPLE_HEALTH_DATA_TYPES, APPLE_HEALTH_PROVIDER
from app.services.health_dates import consecutive_ranges, get_or_create_profile, local_date_for_profile
from app.services.metric_rollups import RAW_RECORD_RETENTION_DAYS
from app.services.nutrition_import import APPLE_NUTRITION_TYPES
from app.services.scores import ScoreRebuildResult, rebuild_derived_scores
from app.services.summaries import rebuild_daily_summaries

logger = logging.getLogger(__name__)

RETENTION = timedelta(days=RAW_RECORD_RETENTION_DAYS)
IMPORTED_TYPES = APPLE_HEALTH_DATA_TYPES - APPLE_NUTRITION_TYPES
FROM_WATCH = case((PRODUCT_TYPE.startswith(WATCH_PRODUCT_PREFIX), 1), else_=0)


@dataclass(frozen=True)
class SampleGroup:
    data_type: str
    day: date
    from_watch: bool
    count: int
    last_received_at: datetime


def rebuild_from_apple_health(
    session: Session, *, user_id: str, start: date, end: date
) -> ScoreRebuildResult:
    start, end = rebuild_apple_health_derived(session, user_id=user_id, start=start, end=end)
    rebuild_daily_summaries(session, user_id=user_id, start=start, end=end)
    return rebuild_derived_scores(
        session, user_id=user_id, start=start, end=end, include_dependents=True
    )


def cleanup_apple_health_samples(session: Session) -> int:
    """Deletes the heart rate and activity samples of every account once their days are summarised."""
    connections = session.execute(
        select(HealthConnection.id, HealthConnection.user_id).where(
            HealthConnection.provider == APPLE_HEALTH_PROVIDER
        )
    ).all()
    session.commit()
    deleted = 0
    for connection_id, user_id in connections:
        try:
            deleted += _cleanup_connection(session, connection_id, user_id)
            session.commit()
        except Exception as exc:
            session.rollback()
            logger.error(
                "Apple Health cleanup failed for connection %s (%s)", connection_id, type(exc).__name__
            )
    return deleted


def _cleanup_connection(session: Session, connection_id: str, user_id: str) -> int:
    if not _import_finished(session, connection_id):
        return 0
    # Storing a sample needs a shared lock on its user, so none can arrive between the rebuild and the delete.
    session.execute(select(User.id).where(User.id == user_id).with_for_update())
    today = local_date_for_profile(get_or_create_profile(session, user_id))
    expired = _expired_groups(session, connection_id, today)
    connection = session.get(HealthConnection, connection_id, populate_existing=True)
    # A queued rebuild can be lost, so the days are summarised again while their samples still exist.
    # After a switch to Fitbit, that would replace the days Fitbit has filled in.
    if connection.status == ConnectionStatus.connected:
        for start, end in consecutive_ranges({group.day for group in expired}):
            rebuild_from_apple_health(session, user_id=user_id, start=start, end=end)
    _record_deleted_counts(session, user_id, [group for group in expired if group.from_watch])
    for group in expired:
        session.execute(
            delete(RawHealthRecord)
            .where(
                RawHealthRecord.connection_id == connection_id,
                RawHealthRecord.data_type == group.data_type,
                RawHealthRecord.civil_date == group.day,
                FROM_WATCH == int(group.from_watch),
            )
            .execution_options(synchronize_session=False)
        )
    return sum(group.count for group in expired)


def _import_finished(session: Session, connection_id: str) -> bool:
    """Later types still need the heart rate of earlier ones: a workout is scored from it."""
    finished = session.execute(
        select(DeviceSyncProgress.data_type, DeviceSyncProgress.phase).where(
            DeviceSyncProgress.connection_id == connection_id,
            DeviceSyncProgress.status == SyncStatus.succeeded,
        )
    ).all()
    required = {(data_type, phase) for data_type in IMPORTED_TYPES for phase in ("current", "historical")}
    return required <= {tuple(row) for row in finished}


def _expired_groups(session: Session, connection_id: str, today: date) -> list[SampleGroup]:
    rows = session.execute(
        select(
            RawHealthRecord.data_type,
            RawHealthRecord.civil_date,
            FROM_WATCH,
            func.count(),
            func.max(RawHealthRecord.updated_at),
        )
        .where(
            RawHealthRecord.connection_id == connection_id,
            RawHealthRecord.data_type.in_(ROLLUP_DATA_TYPES),
        )
        .group_by(RawHealthRecord.data_type, RawHealthRecord.civil_date, FROM_WATCH)
    )
    groups = [
        SampleGroup(data_type, day, bool(from_watch), count, aware(received_at))
        for data_type, day, from_watch, count, received_at in rows
    ]
    # After a gap in syncing, the rest of the last day arrives later, so that day waits for newer samples.
    latest_watch_day: dict[str, date] = {}
    for group in groups:
        if group.from_watch:
            latest_watch_day[group.data_type] = max(
                group.day, latest_watch_day.get(group.data_type, group.day)
            )

    def is_expired(group: SampleGroup) -> bool:
        newest = min(today, latest_watch_day[group.data_type]) if group.from_watch else today
        return group.day < newest - RETENTION and group.last_received_at < utcnow() - RETENTION

    return [group for group in groups if is_expired(group)]


def _record_deleted_counts(session: Session, user_id: str, groups: list[SampleGroup]) -> None:
    counts = {(group.day, group.data_type): group.count for group in groups}
    rollups = session.scalars(
        select(MetricDailyRollup).where(
            MetricDailyRollup.user_id == user_id,
            MetricDailyRollup.metric.in_(ROLLUP_MAPPINGS),
            MetricDailyRollup.civil_date.in_({group.day for group in groups}),
        )
    )
    for rollup in rollups:
        deleted = dict(rollup.metadata_json.get(DELETED_SAMPLES, {}))
        for data_type in ROLLUP_MAPPINGS[rollup.metric].data_types:
            if count := counts.get((rollup.civil_date, data_type)):
                deleted[data_type] = max(count, deleted.get(data_type, 0))
        if deleted:
            rollup.metadata_json = {**rollup.metadata_json, DELETED_SAMPLES: deleted}
    session.flush()

