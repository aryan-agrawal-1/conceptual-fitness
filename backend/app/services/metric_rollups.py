from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta, tzinfo

from sqlalchemy import delete, select
from sqlalchemy.orm import Session

from app.core.security import utcnow
from app.models import (
    DailyBaseline,
    HealthConnection,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
    RawHealthRecord,
)
from app.services.health_dates import get_or_create_profile, timezone_for_profile


HIGH_VOLUME_DATA_TYPES = {
    "heart-rate",
    "time-in-heart-rate-zone",
    "active-energy-burned",
    "total-calories",
    "oxygen-saturation",
    "steps",
    "distance",
}
HIGH_VOLUME_METRICS = {
    "heart_rate",
    "time_in_heart_rate_zone",
    "active_calories",
    "total_calories",
    "oxygen_saturation",
    "steps",
    "distance",
}
MOVEMENT_MINUTE_METRICS = {"steps", "distance"}
MINUTE_ROLLUP_METRICS = {"heart_rate"} | MOVEMENT_MINUTE_METRICS
HOURLY_ROLLUP_METRICS = {"distance", "steps", "total_calories"}
SUM_METRICS = {"time_in_heart_rate_zone", "active_calories", "total_calories", "steps", "distance"}
SOURCE_PLATFORM_PRIORITY = {
    "FITBIT": 0,
    "HEALTH_KIT": 1,
}
EPHEMERAL_RAW_DATA_TYPES = HIGH_VOLUME_DATA_TYPES | {
    "active-zone-minutes",
    "heart-rate-variability",
}
EPHEMERAL_INTERVAL_METRICS = HIGH_VOLUME_METRICS | {"active_zone_minutes"}
RAW_RECORD_RETENTION_DAYS = 2
HEART_RATE_MINUTE_RETENTION_DAYS = 14
ACTIVITY_HOURLY_RETENTION_DAYS = 90
BASELINE_RETENTION_DAYS = 180
MINUTE = timedelta(minutes=1)
HOUR = timedelta(hours=1)


@dataclass(frozen=True)
class HighVolumeRecord:
    data_type: str
    metric: str
    value: float
    unit: str
    source_platform: str | None
    source_device: str | None
    civil_date: date | None
    observed_at: datetime | None = None
    start_time: datetime | None = None
    end_time: datetime | None = None


@dataclass(frozen=True)
class RollupPoint:
    observed_at: datetime
    civil_date: date | None
    value: float
    unit: str
    source_platform: str | None = None
    source_device: str | None = None


@dataclass
class _Aggregate:
    user_id: str
    metric: str
    civil_date: date
    unit: str
    source_platform: str | None
    source_device: str | None
    bucket_start: datetime | None = None
    sum_value: float = 0.0
    sample_count: int = 0
    min_value: float | None = None
    max_value: float | None = None

    @property
    def avg_value(self) -> float | None:
        if self.sample_count <= 0:
            return None
        return self.sum_value / self.sample_count

    def add(
        self,
        total: float,
        *,
        count: int,
        min_value: float | None,
        max_value: float | None,
    ) -> None:
        self.sum_value += total
        self.sample_count += count
        if min_value is not None:
            self.min_value = min_value if self.min_value is None else min(self.min_value, min_value)
        if max_value is not None:
            self.max_value = max_value if self.max_value is None else max(self.max_value, max_value)


def replace_high_volume_rollups(
    session: Session,
    *,
    account: HealthConnection,
    metric: str,
    records: list[HighVolumeRecord],
    range_start: datetime,
    range_end: datetime,
) -> int:
    user_id = account.user_id
    zone = timezone_for_profile(get_or_create_profile(session, user_id))
    bucket_start = _floor(range_start, MINUTE, zone)
    bucket_end = _ceil(range_end, MINUTE, zone)
    affected_dates = _dates_in_range(range_start, range_end)
    affected_dates.update(record.civil_date for record in records if record.civil_date is not None)

    _delete_buckets(session, MetricMinuteRollup, user_id, metric, bucket_start, bucket_end)
    if metric in MINUTE_ROLLUP_METRICS:
        _insert_buckets(session, MetricMinuteRollup, _minute_aggregates(user_id, records, zone))
    if metric in HOURLY_ROLLUP_METRICS:
        # Hours used to start on the UTC hour. In a half-hour time zone the last of those
        # overlaps the first local hour, so clear it as well.
        first_overlap = _floor(range_start, HOUR, zone) - HOUR + timedelta(microseconds=1)
        hour_end = _ceil(range_end, HOUR, zone)
        _delete_buckets(session, MetricHourlyRollup, user_id, metric, first_overlap, hour_end)
        _insert_buckets(session, MetricHourlyRollup, _hourly_aggregates(user_id, records, zone))

    if metric in HOURLY_ROLLUP_METRICS:
        daily = _daily_aggregates_from_buckets(
            session, MetricHourlyRollup, user_id, metric, affected_dates
        )
    elif metric in MINUTE_ROLLUP_METRICS:
        daily = _daily_aggregates_from_buckets(
            session, MetricMinuteRollup, user_id, metric, affected_dates
        )
    else:
        daily = _daily_aggregates(user_id, records)
    _replace_daily_rollups(session, user_id, metric, affected_dates, daily)
    return len(records)


def rollup_points_for_metric(
    session: Session,
    *,
    user_id: str,
    metric: str,
    start: date,
    end: date,
) -> list[RollupPoint]:
    rows = session.scalars(
        select(MetricMinuteRollup)
        .where(
            MetricMinuteRollup.user_id == user_id,
            MetricMinuteRollup.metric == metric,
            MetricMinuteRollup.civil_date >= start,
            MetricMinuteRollup.civil_date <= end,
        )
        .order_by(MetricMinuteRollup.bucket_start)
    ).all()
    return [
        RollupPoint(
            observed_at=row.bucket_start,
            civil_date=row.civil_date,
            value=float((row.sum_value if metric in SUM_METRICS else row.avg_value) or 0.0),
            unit=row.unit,
            source_platform=row.source_platform,
            source_device=row.source_device,
        )
        for row in rows
        if row.avg_value is not None
    ]


def cleanup_high_volume_storage(session: Session, *, today: date) -> dict[str, int]:
    raw_cutoff = today - timedelta(days=RAW_RECORD_RETENTION_DAYS)
    minute_cutoff = today - timedelta(days=HEART_RATE_MINUTE_RETENTION_DAYS)
    hourly_cutoff = today - timedelta(days=ACTIVITY_HOURLY_RETENTION_DAYS)
    baseline_cutoff = today - timedelta(days=BASELINE_RETENTION_DAYS)
    expired_hrv_records = select(RawHealthRecord.id).where(
        RawHealthRecord.data_type == "heart-rate-variability",
        RawHealthRecord.civil_date < raw_cutoff,
    )
    deletions = {
        "metric_samples": delete(MetricSample).where(
            MetricSample.metric.in_(HIGH_VOLUME_METRICS),
            MetricSample.civil_date < raw_cutoff,
        ),
        "intraday_hrv_samples": delete(MetricSample).where(
            MetricSample.raw_record_id.in_(expired_hrv_records)
        ),
        "metric_intervals": delete(MetricInterval).where(
            MetricInterval.metric.in_(EPHEMERAL_INTERVAL_METRICS),
            MetricInterval.civil_date < raw_cutoff,
        ),
        "raw_health_records": delete(RawHealthRecord).where(
            RawHealthRecord.data_type.in_(EPHEMERAL_RAW_DATA_TYPES),
            RawHealthRecord.civil_date < raw_cutoff,
        ),
        "metric_minute_rollups": delete(MetricMinuteRollup).where(
            MetricMinuteRollup.metric.not_in(MINUTE_ROLLUP_METRICS)
            | (MetricMinuteRollup.civil_date < minute_cutoff)
        ),
        "metric_hourly_rollups": delete(MetricHourlyRollup).where(
            MetricHourlyRollup.metric.not_in(HOURLY_ROLLUP_METRICS)
            | (MetricHourlyRollup.civil_date < hourly_cutoff)
        ),
        "daily_baselines": delete(DailyBaseline).where(
            DailyBaseline.baseline_date < baseline_cutoff
        ),
    }
    return {
        name: int(session.execute(statement).rowcount or 0)
        for name, statement in deletions.items()
    }


def _minute_aggregates(
    user_id: str, records: list[HighVolumeRecord], zone: tzinfo
) -> list[_Aggregate]:
    return _aggregate_records(
        user_id, records, lambda record: _bucket_values(record, MINUTE, zone), split_sources=False
    )


def _hourly_aggregates(
    user_id: str, records: list[HighVolumeRecord], zone: tzinfo
) -> list[_Aggregate]:
    return _preferred_sources(
        _aggregate_records(
            user_id, records, lambda record: _bucket_values(record, HOUR, zone), split_sources=True
        )
    )


def _daily_aggregates(user_id: str, records: list[HighVolumeRecord]) -> list[_Aggregate]:
    return _preferred_sources(
        _aggregate_records(user_id, records, _day_values, split_sources=True)
    )


def _aggregate_records(
    user_id: str,
    records: list[HighVolumeRecord],
    values_for: Callable[[HighVolumeRecord], list[tuple[datetime | date, float]]],
    *,
    split_sources: bool,
) -> list[_Aggregate]:
    aggregates: dict[tuple[datetime | date, str | None], _Aggregate] = {}
    for record in records:
        for bucket, value in values_for(record):
            key = (bucket, record.source_platform if split_sources else None)
            aggregate = aggregates.get(key)
            if aggregate is None:
                bucket_start = bucket if isinstance(bucket, datetime) else None
                aggregate = aggregates[key] = _Aggregate(
                    user_id=user_id,
                    metric=record.metric,
                    civil_date=record.civil_date or (bucket_start.date() if bucket_start else bucket),
                    unit=record.unit,
                    source_platform=record.source_platform,
                    source_device=record.source_device,
                    bucket_start=bucket_start,
                )
            aggregate.add(value, count=1, min_value=value, max_value=value)
    return list(aggregates.values())


def _preferred_sources(aggregates: list[_Aggregate]) -> list[_Aggregate]:
    preferred: dict[datetime | date, _Aggregate] = {}
    for aggregate in aggregates:
        bucket = aggregate.bucket_start or aggregate.civil_date
        current = preferred.get(bucket)
        if current is None or _source_sort_key(aggregate) < _source_sort_key(current):
            preferred[bucket] = aggregate
    return list(preferred.values())


def _source_sort_key(aggregate: _Aggregate) -> tuple[int, int, float, str]:
    platform = aggregate.source_platform or ""
    return (
        SOURCE_PLATFORM_PRIORITY.get(platform, 100),
        -aggregate.sample_count,
        -aggregate.sum_value,
        platform,
    )


def _day_values(record: HighVolumeRecord) -> list[tuple[date, float]]:
    instant = record.observed_at or record.start_time
    day = record.civil_date or (instant.date() if instant else None)
    return [(day, record.value)] if day else []


def _bucket_values(
    record: HighVolumeRecord, width: timedelta, zone: tzinfo
) -> list[tuple[datetime, float]]:
    if record.observed_at is not None:
        return [(_floor(record.observed_at, width, zone), record.value)]
    if record.start_time is None or record.end_time is None or record.end_time <= record.start_time:
        return []
    duration = (record.end_time - record.start_time).total_seconds()
    if width == MINUTE and record.metric in MOVEMENT_MINUTE_METRICS and duration > 60:
        return []
    values: list[tuple[datetime, float]] = []
    bucket = _floor(record.start_time, width, zone)
    while bucket < record.end_time:
        next_bucket = bucket + width
        overlap = min(record.end_time, next_bucket) - max(record.start_time, bucket)
        if overlap > timedelta(0):
            values.append((bucket, record.value * overlap.total_seconds() / duration))
        bucket = next_bucket
    return values


def _delete_buckets(
    session: Session,
    model: type[MetricMinuteRollup] | type[MetricHourlyRollup],
    user_id: str,
    metric: str,
    start: datetime,
    end: datetime,
) -> None:
    session.execute(
        delete(model).where(
            model.user_id == user_id,
            model.metric == metric,
            model.bucket_start >= start,
            model.bucket_start < end,
        )
    )


def _insert_buckets(
    session: Session,
    model: type[MetricMinuteRollup] | type[MetricHourlyRollup],
    aggregates: list[_Aggregate],
) -> None:
    now = utcnow()
    for aggregate in aggregates:
        session.add(
            model(
                bucket_start=aggregate.bucket_start,
                source_platform=aggregate.source_platform,
                source_device=aggregate.source_device,
                **_rollup_columns(aggregate, now),
            )
        )


def _rollup_columns(aggregate: _Aggregate, now: datetime) -> dict[str, object]:
    return {
        "user_id": aggregate.user_id,
        "metric": aggregate.metric,
        "civil_date": aggregate.civil_date,
        "avg_value": aggregate.avg_value,
        "min_value": aggregate.min_value,
        "max_value": aggregate.max_value,
        "sum_value": aggregate.sum_value,
        "sample_count": aggregate.sample_count,
        "unit": aggregate.unit,
        "created_at": now,
        "updated_at": now,
    }


def _daily_aggregates_from_buckets(
    session: Session,
    model: type[MetricMinuteRollup] | type[MetricHourlyRollup],
    user_id: str,
    metric: str,
    dates: set[date],
) -> list[_Aggregate]:
    session.flush()
    rows = session.scalars(
        select(model).where(
            model.user_id == user_id,
            model.metric == metric,
            model.civil_date.in_(dates),
        )
    ).all()
    aggregates: dict[date, _Aggregate] = {}
    for row in rows:
        aggregate = aggregates.get(row.civil_date)
        if aggregate is None:
            aggregate = aggregates[row.civil_date] = _Aggregate(
                user_id=user_id,
                metric=metric,
                civil_date=row.civil_date,
                unit=row.unit,
                source_platform=row.source_platform,
                source_device=row.source_device,
            )
        aggregate.add(
            row.sum_value or 0.0,
            count=row.sample_count or 0,
            min_value=row.min_value,
            max_value=row.max_value,
        )
    return list(aggregates.values())


def _replace_daily_rollups(
    session: Session,
    user_id: str,
    metric: str,
    dates: set[date],
    aggregates: list[_Aggregate],
) -> None:
    session.execute(
        delete(MetricDailyRollup).where(
            MetricDailyRollup.user_id == user_id,
            MetricDailyRollup.metric == metric,
            MetricDailyRollup.civil_date.in_(dates),
        )
    )
    now = utcnow()
    for aggregate in aggregates:
        session.add(MetricDailyRollup(metadata_json={}, **_rollup_columns(aggregate, now)))


def _floor(value: datetime, width: timedelta, zone: tzinfo) -> datetime:
    """Buckets start on the user's local clock, so an hour never spans two local days."""
    is_aware = value.tzinfo is not None
    local = value.astimezone(zone) if is_aware else value
    minute = 0 if width == HOUR else local.minute
    floored = local.replace(minute=minute, second=0, microsecond=0)
    return floored.astimezone(UTC) if is_aware else floored


def _ceil(value: datetime, width: timedelta, zone: tzinfo) -> datetime:
    floored = _floor(value, width, zone)
    # Python never calls a skipped or repeated local time equal to the same instant in UTC.
    instant = value.astimezone(UTC) if value.tzinfo is not None else value
    return floored if floored == instant else floored + width


def _dates_in_range(start: datetime, end: datetime) -> set[date]:
    first = start.date()
    if end <= start:
        return {first}
    last = (end - timedelta(microseconds=1)).date()
    return {first + timedelta(days=offset) for offset in range((last - first).days + 1)}
