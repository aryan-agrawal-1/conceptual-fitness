from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
from datetime import UTC, date, datetime, time, timedelta
from statistics import mean, median
from typing import Any

from sqlalchemy import and_, delete, or_, select
from sqlalchemy.orm import Session

from app.core.security import aware
from app.models import (
    HealthConnection,
    MetricDailyRollup,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    User,
)
from app.services.health_dates import (
    consecutive_ranges,
    date_range,
    get_or_create_profile,
    local_date_for_profile,
    timezone_for_profile,
)
from app.services.hrv import APPLE_HEALTH_PLATFORM, HRV_METRIC, SDNN
from app.services.metric_rollups import HighVolumeRecord, replace_high_volume_rollups
from app.services.workout_records import normalize_provider_workout, remove_provider_workouts

SLEEP_ANALYSIS = "HKCategoryTypeIdentifierSleepAnalysis"
WRIST_TEMPERATURE = "HKQuantityTypeIdentifierAppleSleepingWristTemperature"
WORKOUT = "HKWorkoutTypeIdentifier"
HEART_RATE = "HKQuantityTypeIdentifierHeartRate"
STEP_COUNT = "HKQuantityTypeIdentifierStepCount"
DISTANCE = "HKQuantityTypeIdentifierDistanceWalkingRunning"
ACTIVE_ENERGY = "HKQuantityTypeIdentifierActiveEnergyBurned"
BASAL_ENERGY = "HKQuantityTypeIdentifierBasalEnergyBurned"
WRIST_TEMPERATURE_METRIC = "wrist_temperature"
SKIN_TEMPERATURE_VARIATION = "skin_temperature_variation"
WATCH_PRODUCT_PREFIX = "Watch"
PRODUCT_TYPE = RawHealthRecord.raw_json["source"]["product_type"].as_string()
# Daily rollup metadata: how many watch samples of each type the cleanup deleted for that day.
DELETED_SAMPLES = "deleted_samples"
SLEEP_SESSION_GAP = timedelta(minutes=30)
NIGHT_MARGIN = timedelta(days=1)
WHOLE_NIGHT_MARGIN = timedelta(days=2)
NIGHT_FIELDS = (
    "civil_date",
    "minutes_asleep",
    "minutes_awake",
    "minutes_in_sleep_period",
    "stages_summary",
    "stages",
    "is_main_sleep",
)
TEMPERATURE_REFERENCE_DAYS = 60
TEMPERATURE_MIN_REFERENCE_NIGHTS = 5
NIGHTLY_WINDOW_METRICS = ("respiratory_rate", "oxygen_saturation")

ASLEEP_UNSPECIFIED = 1
AWAKE = 2
SLEEP_STAGE_NAMES = {3: "light", 4: "deep", 5: "rem"}
ASLEEP_VALUES = {ASLEEP_UNSPECIFIED, *SLEEP_STAGE_NAMES}


@dataclass(frozen=True)
class SampleMapping:
    metric: str
    unit: str
    accepted_unit: str
    scale: float = 1.0
    measurement_type: str | None = None
    watch_only: bool = True


SAMPLE_MAPPINGS: dict[str, SampleMapping] = {
    "HKQuantityTypeIdentifierRestingHeartRate": SampleMapping("resting_heart_rate", "bpm", "count/min"),
    "HKQuantityTypeIdentifierHeartRateVariabilitySDNN": SampleMapping(
        HRV_METRIC, "ms", "ms", measurement_type=SDNN
    ),
    "HKQuantityTypeIdentifierRespiratoryRate": SampleMapping(
        "respiratory_rate", "breaths_per_min", "count/min"
    ),
    "HKQuantityTypeIdentifierOxygenSaturation": SampleMapping("oxygen_saturation", "percent", "%", scale=100),
    WRIST_TEMPERATURE: SampleMapping(WRIST_TEMPERATURE_METRIC, "celsius", "degC"),
    "HKQuantityTypeIdentifierVO2Max": SampleMapping("vo2_max", "ml_per_kg_min", "ml/kg*min"),
    "HKQuantityTypeIdentifierBodyMass": SampleMapping("weight", "kg", "kg", watch_only=False),
    "HKQuantityTypeIdentifierHeight": SampleMapping("height", "meters", "m", watch_only=False),
}
DATED_BY_END = frozenset({SLEEP_ANALYSIS, WRIST_TEMPERATURE})


@dataclass(frozen=True)
class RollupMapping:
    data_types: tuple[str, ...]
    unit: str
    accepted_unit: str
    instant: bool = False


ROLLUP_MAPPINGS: dict[str, RollupMapping] = {
    "heart_rate": RollupMapping((HEART_RATE,), "bpm", "count/min", instant=True),
    "steps": RollupMapping((STEP_COUNT,), "count", "count"),
    "distance": RollupMapping((DISTANCE,), "meters", "m"),
    "active_calories": RollupMapping((ACTIVE_ENERGY,), "kcal", "kcal"),
    "total_calories": RollupMapping((ACTIVE_ENERGY, BASAL_ENERGY), "kcal", "kcal"),
}
ROLLUP_DATA_TYPES = frozenset(data_type for item in ROLLUP_MAPPINGS.values() for data_type in item.data_types)
WORKOUT_TYPES = {
    "traditional_strength_training": "strength_training",
    "functional_strength_training": "strength_training",
    "core_training": "strength_training",
    "high_intensity_interval_training": "hiit",
    "cross_training": "circuit_training",
    "mixed_cardio": "cardio",
    "stair_climbing": "stair_climbing_cardio",
}


def recorded_by_watch(sample: dict[str, Any]) -> bool:
    product_type = (sample.get("source") or {}).get("product_type") or ""
    return product_type.startswith(WATCH_PRODUCT_PREFIX)


def normalize_apple_sample(session: Session, connection: HealthConnection, record: RawHealthRecord) -> bool:
    session.execute(delete(MetricSample).where(MetricSample.raw_record_id == record.id))
    sample = record.raw_json or {}
    if record.data_type == WORKOUT:
        return normalize_apple_workout(session, connection, record)
    mapping = SAMPLE_MAPPINGS.get(record.data_type)
    value = sample.get("value")
    if mapping is None or value is None or sample.get("unit") != mapping.accepted_unit:
        return False
    if mapping.watch_only and not recorded_by_watch(sample):
        return False
    session.add(
        MetricSample(
            user_id=record.user_id,
            raw_record_id=record.id,
            metric=mapping.metric,
            observed_at=record.end_time if record.data_type in DATED_BY_END else record.start_time,
            civil_date=record.civil_date,
            value=float(value) * mapping.scale,
            unit=mapping.unit,
            source_platform=APPLE_HEALTH_PLATFORM,
            source_device=record.source_device,
            measurement_type=mapping.measurement_type,
        )
    )
    return True


def normalize_apple_workout(session: Session, connection: HealthConnection, record: RawHealthRecord) -> bool:
    sample = record.raw_json or {}
    if not recorded_by_watch(sample):
        remove_provider_workouts(session, raw_record_ids=[record.id])
        return False
    details = sample.get("workout") or {}
    activity = str(details.get("activity_type") or "other")
    normalize_provider_workout(
        session,
        account=connection,
        raw_record=record,
        payload={**details, "exerciseType": WORKOUT_TYPES.get(activity, activity)},
        start_time=record.start_time,
        end_time=record.end_time,
    )
    return True


def rebuild_apple_health_derived(
    session: Session, *, user_id: str, start: date, end: date
) -> tuple[date, date]:
    """Rebuilds what is derived from raw records and returns the dates whose summaries are now stale."""
    session.execute(select(User.id).where(User.id == user_id).with_for_update())
    rebuild_apple_activity_rollups(session, user_id=user_id, start=start, end=end)
    changed_nights = rebuild_apple_sleep_sessions(session, user_id=user_id, start=start, end=end)
    last = rebuild_wrist_temperature_variation(session, user_id=user_id, start=start, end=end)
    return min({start} | changed_nights), max({last} | changed_nights)


def rebuild_apple_sleep_sessions(session: Session, *, user_id: str, start: date, end: date) -> set[date]:
    """Rebuilds the nights around the range and returns the wake dates that changed.

    A night is dated by when it ends, so a segment from the evening before, or a record dated in
    an earlier time zone, can belong to a night on a neighbouring date.
    """
    profile = get_or_create_profile(session, user_id)
    zone = timezone_for_profile(profile)
    rebuild_from = datetime.combine(start - NIGHT_MARGIN, time.min, zone).astimezone(UTC)
    rebuild_until = datetime.combine(end + timedelta(days=1) + NIGHT_MARGIN, time.min, zone).astimezone(UTC)

    def overlaps_rebuild(item: SleepSession) -> bool:
        return aware(item.start_time) < rebuild_until and aware(item.end_time) > rebuild_from

    segments = _watch_sleep_segments(
        session, user_id, rebuild_from - WHOLE_NIGHT_MARGIN, rebuild_until + WHOLE_NIGHT_MARGIN
    )
    nights = [
        sleep_session_from_segments(user_id, group, local_date_for_profile(profile, group[-1].end_time))
        for group in group_segments(segments)
    ]
    nights = [night for night in nights if night is not None]
    longest_by_date: dict[date, SleepSession] = {}
    for night in nights:
        current = longest_by_date.get(night.civil_date)
        if current is None or night.minutes_asleep > current.minutes_asleep:
            longest_by_date[night.civil_date] = night
    for night in nights:
        night.is_main_sleep = longest_by_date[night.civil_date] is night

    rebuilt = {night.raw_record_id: night for night in nights if overlaps_rebuild(night)}
    stored = session.scalars(
        select(SleepSession)
        .join(RawHealthRecord, RawHealthRecord.id == SleepSession.raw_record_id)
        .where(
            SleepSession.user_id == user_id,
            RawHealthRecord.data_type == SLEEP_ANALYSIS,
            RawHealthRecord.source_platform == APPLE_HEALTH_PLATFORM,
            or_(
                and_(SleepSession.start_time < rebuild_until, SleepSession.end_time > rebuild_from),
                SleepSession.raw_record_id.in_(list(rebuilt)),
            ),
        )
    ).all()
    outdated = []
    for night in stored:
        replacement = rebuilt.get(night.raw_record_id)
        if replacement is not None and _is_same_night(night, replacement):
            del rebuilt[night.raw_record_id]
        else:
            outdated.append(night)
    changed_dates = {night.civil_date for night in [*outdated, *rebuilt.values()] if night.civil_date}
    session.execute(delete(SleepSession).where(SleepSession.id.in_([night.id for night in outdated])))
    session.add_all(rebuilt.values())
    session.flush()
    return changed_dates


def _watch_sleep_segments(
    session: Session, user_id: str, start: datetime, end: datetime
) -> list[RawHealthRecord]:
    records = session.scalars(
        select(RawHealthRecord).where(
            RawHealthRecord.user_id == user_id,
            RawHealthRecord.data_type == SLEEP_ANALYSIS,
            RawHealthRecord.source_platform == APPLE_HEALTH_PLATFORM,
            RawHealthRecord.start_time < end,
            RawHealthRecord.end_time > start,
        )
    ).all()
    return sorted(
        (
            record
            for record in records
            if recorded_by_watch(record.raw_json or {})
            and (record.raw_json or {}).get("category_value") in ASLEEP_VALUES | {AWAKE}
        ),
        key=lambda record: (record.start_time, record.end_time),
    )


def _is_same_night(stored: SleepSession, rebuilt: SleepSession) -> bool:
    return (aware(stored.start_time), aware(stored.end_time)) == (
        aware(rebuilt.start_time),
        aware(rebuilt.end_time),
    ) and all(getattr(stored, name) == getattr(rebuilt, name) for name in NIGHT_FIELDS)


def group_segments(segments: list[RawHealthRecord]) -> list[list[RawHealthRecord]]:
    groups: list[list[RawHealthRecord]] = []
    for segment in segments:
        if groups and segment.start_time - max(item.end_time for item in groups[-1]) <= SLEEP_SESSION_GAP:
            groups[-1].append(segment)
        else:
            groups.append([segment])
    return groups


def sleep_session_from_segments(
    user_id: str, segments: list[RawHealthRecord], wake_date: date
) -> SleepSession | None:
    values = [(segment.raw_json or {}).get("category_value") for segment in segments]
    durations = [minutes_between(segment.start_time, segment.end_time) for segment in segments]
    asleep_minutes = sum(
        minutes for minutes, value in zip(durations, values) if value in ASLEEP_VALUES
    )
    awake_minutes = sum(minutes for minutes, value in zip(durations, values) if value == AWAKE)
    if asleep_minutes <= 0:
        return None
    start_time = min(segment.start_time for segment in segments)
    end_time = max(segment.end_time for segment in segments)
    staged = ASLEEP_UNSPECIFIED not in values
    stages = [
        {
            "type": SLEEP_STAGE_NAMES.get(value, "awake"),
            "startTime": segment.start_time.isoformat(),
            "endTime": segment.end_time.isoformat(),
        }
        for segment, value in zip(segments, values)
    ] if staged else []
    return SleepSession(
        user_id=user_id,
        raw_record_id=segments[0].id,
        start_time=start_time,
        end_time=end_time,
        civil_date=wake_date,
        minutes_asleep=round(asleep_minutes),
        minutes_awake=round(awake_minutes),
        minutes_in_sleep_period=round(minutes_between(start_time, end_time)),
        stages_summary=stage_summary(stages, durations),
        stages=stages,
    )


def stage_summary(stages: list[dict[str, str]], durations: list[float]) -> list[dict[str, Any]]:
    totals: dict[str, float] = {}
    counts: dict[str, int] = {}
    for stage, minutes in zip(stages, durations):
        totals[stage["type"]] = totals.get(stage["type"], 0.0) + minutes
        counts[stage["type"]] = counts.get(stage["type"], 0) + 1
    return [
        {"type": stage_type, "minutes": round(minutes), "count": counts[stage_type]}
        for stage_type, minutes in totals.items()
    ]


def minutes_between(start: datetime, end: datetime) -> float:
    return max(0.0, (end - start).total_seconds() / 60)


def rebuild_wrist_temperature_variation(session: Session, *, user_id: str, start: date, end: date) -> date:
    profile = get_or_create_profile(session, user_id)
    last = max(end, min(end + timedelta(days=TEMPERATURE_REFERENCE_DAYS), local_date_for_profile(profile)))
    absolute = session.scalars(
        select(MetricSample)
        .where(
            MetricSample.user_id == user_id,
            MetricSample.metric == WRIST_TEMPERATURE_METRIC,
            MetricSample.civil_date >= start - timedelta(days=TEMPERATURE_REFERENCE_DAYS),
            MetricSample.civil_date <= last,
        )
        .order_by(MetricSample.observed_at)
    ).all()
    session.execute(
        delete(MetricSample).where(
            MetricSample.user_id == user_id,
            MetricSample.metric == SKIN_TEMPERATURE_VARIATION,
            MetricSample.source_platform == APPLE_HEALTH_PLATFORM,
            MetricSample.civil_date >= start,
            MetricSample.civil_date <= last,
        )
    )
    by_night: dict[date, list[MetricSample]] = {}
    for sample in absolute:
        by_night.setdefault(sample.civil_date, []).append(sample)
    nightly = {night: mean(sample.value for sample in samples) for night, samples in by_night.items()}
    for night, samples in sorted(by_night.items()):
        if not start <= night <= last:
            continue
        reference = [
            value
            for other, value in nightly.items()
            if night - timedelta(days=TEMPERATURE_REFERENCE_DAYS) <= other < night
        ]
        if len(reference) < TEMPERATURE_MIN_REFERENCE_NIGHTS:
            continue
        anchor = samples[-1]
        session.add(
            MetricSample(
                user_id=user_id,
                raw_record_id=anchor.raw_record_id,
                metric=SKIN_TEMPERATURE_VARIATION,
                observed_at=anchor.observed_at,
                civil_date=night,
                value=nightly[night] - float(median(reference)),
                unit="celsius",
                source_platform=APPLE_HEALTH_PLATFORM,
                source_device=anchor.source_device,
            )
        )
    session.flush()
    return last


def rebuild_apple_activity_rollups(session: Session, *, user_id: str, start: date, end: date) -> None:
    zone = timezone_for_profile(get_or_create_profile(session, user_id))

    def start_of(day: date) -> datetime:
        return datetime.combine(day, time.min, zone)

    records = session.scalars(
        select(RawHealthRecord).where(
            RawHealthRecord.user_id == user_id,
            RawHealthRecord.source_platform == APPLE_HEALTH_PLATFORM,
            RawHealthRecord.data_type.in_(ROLLUP_DATA_TYPES),
            RawHealthRecord.start_time >= start_of(start),
            RawHealthRecord.start_time < start_of(end + timedelta(days=1)),
        )
    ).all()
    if not records:
        return
    connection = session.get(HealthConnection, records[0].connection_id)
    records = [record for record in records if recorded_by_watch(record.raw_json or {})]
    cleaned_days = _days_missing_deleted_samples(session, user_id, start, end, records)
    for metric, mapping in ROLLUP_MAPPINGS.items():
        kept_days = cleaned_days.get(metric, set())
        usable = [
            high_volume_record(record, metric, mapping)
            for record in records
            if record.data_type in mapping.data_types
            and record.civil_date not in kept_days
            and (record.raw_json or {}).get("unit") == mapping.accepted_unit
            and (record.raw_json or {}).get("value") is not None
        ]
        for first, last in consecutive_ranges(set(date_range(start, end)) - kept_days):
            range_start, range_end = start_of(first), start_of(last + timedelta(days=1))
            replace_high_volume_rollups(
                session,
                account=connection,
                metric=metric,
                records=[
                    record
                    for record in usable
                    if range_start <= (record.observed_at or record.start_time) < range_end
                ],
                range_start=range_start,
                range_end=range_end,
            )
    session.flush()


def _days_missing_deleted_samples(
    session: Session, user_id: str, start: date, end: date, records: list[RawHealthRecord]
) -> dict[str, set[date]]:
    """Days by metric whose samples were cleaned up and have not all been uploaded again.

    Their totals can no longer be worked out from what is stored, so the saved ones stay.
    """
    stored = Counter((record.civil_date, record.data_type) for record in records)
    rollups = session.execute(
        select(
            MetricDailyRollup.metric, MetricDailyRollup.civil_date, MetricDailyRollup.metadata_json
        ).where(
            MetricDailyRollup.user_id == user_id,
            MetricDailyRollup.metric.in_(ROLLUP_MAPPINGS),
            # A record keeps the date of the time zone it was stored in, which can be a neighbouring day.
            MetricDailyRollup.civil_date >= start - timedelta(days=1),
            MetricDailyRollup.civil_date <= end + timedelta(days=1),
        )
    )
    missing: dict[str, set[date]] = {}
    for metric, day, metadata in rollups:
        deleted = metadata.get(DELETED_SAMPLES, {})
        if any(stored[day, data_type] < count for data_type, count in deleted.items()):
            missing.setdefault(metric, set()).add(day)
    return missing


def high_volume_record(record: RawHealthRecord, metric: str, mapping: RollupMapping) -> HighVolumeRecord:
    value = float(record.raw_json["value"])
    timing = (
        {"observed_at": aware(record.start_time)}
        if mapping.instant
        else {"start_time": aware(record.start_time), "end_time": aware(record.end_time)}
    )
    return HighVolumeRecord(
        metric=metric,
        value=value,
        unit=mapping.unit,
        source_platform=APPLE_HEALTH_PLATFORM,
        source_device=record.source_device,
        civil_date=record.civil_date,
        **timing,
    )
