from __future__ import annotations

import logging
import math
from dataclasses import dataclass
from datetime import date, datetime
from typing import Annotated, Any, Literal

from pydantic import AwareDatetime, BaseModel, Field, StringConstraints, field_validator, model_validator
from sqlalchemy import delete, select
from sqlalchemy.orm import Session

from app.core.security import token_digest, utcnow
from app.models import (
    ConnectionStatus,
    DeletedDeviceRecord,
    DeviceSyncProgress,
    HealthConnection,
    RawHealthRecord,
    SleepSession,
    SyncStatus,
    User,
)
from app.services.apple_health_mapping import (
    DATED_BY_END,
    ROLLUP_DATA_TYPES,
    SAMPLE_MAPPINGS,
    SLEEP_ANALYSIS,
    WORKOUT,
    normalize_apple_sample,
)
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.hrv import APPLE_HEALTH_PLATFORM
from app.services.normalization import _content_hash, remove_normalized_records
from app.services.nutrition_import import (
    APPLE_NUTRITION_TYPES,
    import_apple_nutrition,
    remove_apple_nutrition,
)
from app.services.oauth import disconnect_other_connections, revoke_replaced_tokens
from app.services.workout_records import remove_provider_workouts

logger = logging.getLogger(__name__)

APPLE_HEALTH_PROVIDER = "apple_health"
APPLE_HEALTH_DATA_TYPES = ROLLUP_DATA_TYPES | SAMPLE_MAPPINGS.keys() | {SLEEP_ANALYSIS, WORKOUT} | APPLE_NUTRITION_TYPES
RecordId = Annotated[str, StringConstraints(min_length=1, max_length=64)]
ShortText = Annotated[str, StringConstraints(max_length=255)]


class DeviceIngestionError(RuntimeError):
    pass


class DeviceSampleSource(BaseModel):
    bundle_id: ShortText | None = None
    name: ShortText | None = None
    device_name: ShortText | None = None
    device_model: ShortText | None = None
    product_type: ShortText | None = None


class DeviceSample(BaseModel):
    id: RecordId
    start: AwareDatetime
    end: AwareDatetime
    value: float | None = Field(default=None, allow_inf_nan=False)
    unit: Annotated[str, StringConstraints(max_length=32)] | None = None
    nutrients: dict[ShortText, float] | None = Field(default=None, max_length=20)
    standalone: bool | None = None
    category_value: int | None = None
    source: DeviceSampleSource | None = None
    metadata: dict[ShortText, str | float | int | bool] = Field(default_factory=dict, max_length=50)
    workout: dict[ShortText, str | float | int | bool | None] | None = Field(default=None, max_length=50)

    @model_validator(mode="after")
    def ends_after_start(self) -> DeviceSample:
        if self.end < self.start:
            raise ValueError("end must not be before start")
        return self

    @field_validator("metadata", "workout", "nutrients")
    @classmethod
    def finite_numbers(cls, values: dict[str, Any] | None) -> dict[str, Any] | None:
        if values and any(isinstance(value, float) and not math.isfinite(value) for value in values.values()):
            raise ValueError("numbers must be finite")
        return values


class DeviceBatch(BaseModel):
    data_type: Annotated[str, StringConstraints(max_length=80)]
    phase: Literal["current", "historical"]
    range_start: date
    range_end: date
    samples: list[DeviceSample] = Field(default_factory=list, max_length=1000)
    deleted_ids: list[RecordId] = Field(default_factory=list, max_length=1000)
    final: bool = False


@dataclass(frozen=True)
class DeviceBatchResult:
    stored: int
    unchanged: int
    ignored: int
    deleted: int
    progress: DeviceSyncProgress
    rebuild_range: tuple[date, date] | None


def active_apple_health_connection(session: Session, user_id: str) -> HealthConnection | None:
    return session.scalar(
        select(HealthConnection).where(
            HealthConnection.user_id == user_id,
            HealthConnection.provider == APPLE_HEALTH_PROVIDER,
            HealthConnection.status != ConnectionStatus.disconnected,
        )
    )


async def connect_apple_health(session: Session, user: User) -> HealthConnection:
    session.execute(select(User.id).where(User.id == user.id).with_for_update())
    connection = session.scalar(
        select(HealthConnection).where(
            HealthConnection.user_id == user.id,
            HealthConnection.provider == APPLE_HEALTH_PROVIDER,
        )
    )
    replaced_tokens = disconnect_other_connections(session, user.id, keep=connection)
    if connection is None:
        connection = HealthConnection(user_id=user.id, provider=APPLE_HEALTH_PROVIDER)
    elif connection.status == ConnectionStatus.disconnected:
        connection.connected_at = utcnow()
    connection.status = ConnectionStatus.connected
    connection.disconnected_at = None
    connection.last_error = None
    session.add(connection)
    session.commit()
    session.refresh(connection)
    if replaced_tokens:
        from app.google_health.client import GoogleHealthClient

        await revoke_replaced_tokens(GoogleHealthClient(), replaced_tokens)
    return connection


def ingest_device_batch(session: Session, connection: HealthConnection, batch: DeviceBatch) -> DeviceBatchResult:
    if batch.data_type not in APPLE_HEALTH_DATA_TYPES:
        raise DeviceIngestionError("Unsupported data type")
    if batch.range_start > batch.range_end:
        raise DeviceIngestionError("Invalid sync window")

    profile = get_or_create_profile(session, connection.user_id)
    affected_dates: set[date] = set()
    samples = [sample.model_dump(mode="json", exclude_none=True) for sample in batch.samples]
    sample_ids = [sample["id"] for sample in samples]
    tombstoned = set(
        session.scalars(
            select(DeletedDeviceRecord.source_record_id).where(
                DeletedDeviceRecord.connection_id == connection.id,
                DeletedDeviceRecord.source_record_id.in_(sample_ids + batch.deleted_ids),
            )
        )
    )
    existing = {
        record.source_record_id: record
        for record in session.scalars(
            select(RawHealthRecord).where(
                RawHealthRecord.connection_id == connection.id,
                RawHealthRecord.data_type == batch.data_type,
                RawHealthRecord.source_record_id.in_(sample_ids),
            )
        )
    }

    stored = unchanged = ignored = 0
    changed_records: list[RawHealthRecord] = []
    for sample in samples:
        if sample["id"] in tombstoned:
            ignored += 1
            continue
        content_hash = _content_hash(sample)
        record = existing.get(sample["id"])
        if record is not None and record.content_hash == content_hash:
            unchanged += 1
            continue
        if record is None:
            record = RawHealthRecord(
                user_id=connection.user_id,
                connection_id=connection.id,
                data_type=batch.data_type,
                source_record_id=sample["id"],
            )
            existing[sample["id"]] = record
        elif record.civil_date:
            affected_dates.add(record.civil_date)
        start_time = datetime.fromisoformat(sample["start"])
        end_time = datetime.fromisoformat(sample["end"])
        source = sample.get("source") or {}
        record.raw_json = sample
        record.content_hash = content_hash
        record.source_platform = APPLE_HEALTH_PLATFORM
        record.source_device = source.get("device_name") or source.get("name")
        record.start_time = start_time
        record.end_time = end_time
        record.civil_date = local_date_for_profile(
            profile, end_time if batch.data_type in DATED_BY_END else start_time
        )
        affected_dates.add(record.civil_date)
        session.add(record)
        changed_records.append(record)
        stored += 1
    session.flush()
    is_nutrition = batch.data_type in APPLE_NUTRITION_TYPES
    if is_nutrition:
        import_apple_nutrition(session, changed_records)
    else:
        for record in changed_records:
            normalize_apple_sample(session, connection, record)

    new_tombstones = [record_id for record_id in dict.fromkeys(batch.deleted_ids) if record_id not in tombstoned]
    deleted_records = session.scalars(
        select(RawHealthRecord).where(
            RawHealthRecord.connection_id == connection.id,
            RawHealthRecord.source_record_id.in_(batch.deleted_ids),
        )
    ).all() if batch.deleted_ids else []
    affected_dates.update(record.civil_date for record in deleted_records if record.civil_date)
    deleted_record_ids = [record.id for record in deleted_records]
    if deleted_record_ids:
        affected_dates.update(
            session.scalars(
                select(SleepSession.civil_date).where(
                    SleepSession.raw_record_id.in_(deleted_record_ids),
                    SleepSession.civil_date.is_not(None),
                )
            )
        )
        remove_apple_nutrition(session, deleted_records)
        remove_provider_workouts(session, raw_record_ids=deleted_record_ids)
        remove_normalized_records(session, deleted_record_ids)
        session.execute(delete(RawHealthRecord).where(RawHealthRecord.id.in_(deleted_record_ids)))
    session.add_all(
        DeletedDeviceRecord(connection_id=connection.id, source_record_id=record_id)
        for record_id in new_tombstones
    )

    progress = progress_for(session, connection, batch)
    progress.samples_received += len(samples)
    progress.deletions_received += len(batch.deleted_ids)
    # Food and water feed no summary or score, so they need no rebuild.
    if affected_dates and not is_nutrition:
        pending = affected_dates | {
            day for day in (progress.pending_rebuild_start, progress.pending_rebuild_end) if day
        }
        progress.pending_rebuild_start, progress.pending_rebuild_end = min(pending), max(pending)
    rebuild_range = None
    if batch.final:
        progress.status = SyncStatus.succeeded
        progress.completed_at = utcnow()
        if progress.pending_rebuild_start and progress.pending_rebuild_end:
            rebuild_range = (progress.pending_rebuild_start, progress.pending_rebuild_end)
        if batch.phase == "current":
            connection.last_sync_at = utcnow()
    session.add(progress)
    session.commit()
    logger.info(
        "Device batch stored user=%s type=%s phase=%s stored=%d unchanged=%d ignored=%d deleted=%d final=%s",
        token_digest(connection.user_id)[:12],
        batch.data_type,
        batch.phase,
        stored,
        unchanged,
        ignored,
        len(deleted_records),
        batch.final,
    )
    return DeviceBatchResult(
        stored=stored,
        unchanged=unchanged,
        ignored=ignored,
        deleted=len(deleted_records),
        progress=progress,
        rebuild_range=rebuild_range,
    )


def mark_rebuild_queued(session: Session, progress: DeviceSyncProgress) -> None:
    progress.pending_rebuild_start = None
    progress.pending_rebuild_end = None
    session.commit()


def progress_for(session: Session, connection: HealthConnection, batch: DeviceBatch) -> DeviceSyncProgress:
    progress = session.scalar(
        select(DeviceSyncProgress).where(
            DeviceSyncProgress.connection_id == connection.id,
            DeviceSyncProgress.data_type == batch.data_type,
            DeviceSyncProgress.phase == batch.phase,
        )
    )
    if progress is None:
        progress = DeviceSyncProgress(
            connection_id=connection.id,
            data_type=batch.data_type,
            phase=batch.phase,
            samples_received=0,
            deletions_received=0,
        )
    if (progress.range_start, progress.range_end) != (batch.range_start, batch.range_end):
        progress.range_start = batch.range_start
        progress.range_end = batch.range_end
        progress.completed_at = None
    progress.status = SyncStatus.running
    return progress
