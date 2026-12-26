from __future__ import annotations

import hashlib
import json
from datetime import date, datetime, time
from typing import Any

from sqlalchemy import delete, select
from sqlalchemy.orm import Session

from app.google_health.data_types import DATA_TYPE_SPECS, DataTypeSpec
from app.models import (
    HealthConnection,
    MetricInterval,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    Workout,
)
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    parse_utc_offset,
)
from app.services.metric_rollups import HighVolumeRecord
from app.services.nutrition_import import import_google_nutrition
from app.services.hrv import HRV_METRIC, hrv_measurement
from app.services.workout_records import normalize_provider_workout

NORMALIZED_MODELS = {
    "interval": MetricInterval,
    "sample": MetricSample,
    "sleep": SleepSession,
    "workout": Workout,
}
MILLI_UNIT_KEYS = {
    "distance": ("millimeters", "meters"),
    "height": ("heightMillimeters", "meters"),
    "weight": ("weightGrams", "weightKilograms"),
}
NUMERIC_VALUE_KEYS = (
    "count",
    "countSum",
    "value",
    "bpm",
    "beatsPerMinute",
    "percentage",
    "rate",
    "mean",
    "average",
    "avg",
    "milliseconds",
    "duration",
    "durationSeconds",
    "seconds",
    "calories",
    "kilocalories",
    "meters",
    "heightMeters",
    "distanceMeters",
    "breathsPerMinute",
    "heightMillimeters",
    "weightKilograms",
    "weightGrams",
    "vo2MillilitersPerMinuteKilogram",
    "millilitersPerMinuteKilogram",
    "bloodGlucoseMilligramsPerDeciliter",
    "minBeatsPerMinute",
    "maxBeatsPerMinute",
    "lowerBound",
    "upperBound",
)


def upsert_raw_and_normalized(
    session: Session,
    *,
    account: HealthConnection,
    data_type: str,
    data_point: dict[str, Any],
) -> RawHealthRecord:
    spec = DATA_TYPE_SPECS[data_type]
    source_record_id, raw_hash = record_identity(data_type, data_point)
    payload = data_point.get(spec.payload_key, {})
    source = data_point.get("dataSource", {})
    device = source.get("device") or {}

    raw_record = session.scalar(
        select(RawHealthRecord).where(
            RawHealthRecord.connection_id == account.id,
            RawHealthRecord.data_type == data_type,
            RawHealthRecord.source_record_id == source_record_id,
        )
    )
    if raw_record is None:
        raw_record = RawHealthRecord(
            user_id=account.user_id,
            connection_id=account.id,
            data_type=data_type,
            source_record_id=source_record_id,
        )
    elif (
        raw_record.content_hash == raw_hash
        and _normalized_exists(session, raw_record.id, spec.storage)
    ):
        if spec.storage == "sleep":
            _refresh_sleep_date(session, account, raw_record, payload)
        return raw_record

    raw_record.raw_json = data_point
    raw_record.content_hash = raw_hash
    raw_record.source_platform = source.get("platform")
    raw_record.source_device = device.get("displayName")
    raw_record.start_time, raw_record.end_time = _record_times(payload)
    if spec.storage == "sleep":
        raw_record.civil_date = _sleep_wake_date(session, account, payload)
    else:
        raw_record.civil_date = _civil_or_start_date(payload, raw_record.start_time)
    session.add(raw_record)
    session.flush()

    if spec.storage in {"interval", "sample", "sleep"}:
        _delete_normalized(session, NORMALIZED_MODELS[spec.storage], [raw_record.id])
    if spec.storage in {"interval", "sample"}:
        _normalize_measurement(session, raw_record, spec, payload)
    elif spec.storage == "sleep":
        _normalize_sleep(session, raw_record, payload)
    elif spec.storage == "workout" and raw_record.start_time and raw_record.end_time:
        normalize_provider_workout(
            session,
            account=account,
            raw_record=raw_record,
            payload=payload,
            start_time=raw_record.start_time,
            end_time=raw_record.end_time,
        )
    elif spec.storage in {"food", "water"}:
        import_google_nutrition(session, raw_record, payload)
    return raw_record


def record_identity(data_type: str, data_point: dict[str, Any]) -> tuple[str, str]:
    content_hash = _content_hash(data_point)
    source_id = data_point.get("name") or data_point.get("dataPointName")
    return source_id or _unnamed_record_id(data_type, data_point), content_hash


def _unnamed_record_id(data_type: str, data_point: dict[str, Any]) -> str:
    """Google renames devices on old readings and revises daily ones, so neither makes a new reading."""
    spec = DATA_TYPE_SPECS[data_type]
    source = _dict_or_empty(data_point.get("dataSource"))
    if spec.filter_time_path.endswith(".date"):
        day = _record_civil_date(_dict_or_empty(data_point.get(spec.payload_key)))
        if day is not None:
            return f"{data_type}:{source.get('platform')}:{day.isoformat()}"
    device = _dict_or_empty(source.get("device"))
    unlabelled_device = {key: value for key, value in device.items() if key != "displayName"}
    unlabelled = data_point | {"dataSource": source | {"device": unlabelled_device}}
    return f"{data_type}:{_content_hash(unlabelled)}"


def _normalized_exists(session: Session, raw_record_id: str, storage: str) -> bool:
    model = NORMALIZED_MODELS.get(storage)
    if model is None:
        return True
    return session.scalar(select(model.id).where(model.raw_record_id == raw_record_id).limit(1)) is not None


def high_volume_records_for_points(
    *,
    data_type: str,
    points: list[dict[str, Any]],
) -> list[HighVolumeRecord]:
    spec = DATA_TYPE_SPECS[data_type]
    return [
        record
        for point in points
        if (record := _high_volume_record(spec, point)) is not None
    ]


def _high_volume_record(
    spec: DataTypeSpec,
    point: dict[str, Any],
) -> HighVolumeRecord | None:
    payload = _dict_or_empty(point.get(spec.payload_key))
    source = _dict_or_empty(point.get("dataSource"))
    device = _dict_or_empty(source.get("device"))
    start_time, _ = _record_times(payload)
    measurement = _measurement(spec, payload)
    if measurement is None:
        return None
    instant = measurement.get("observed_at") or measurement.get("start_time")
    return HighVolumeRecord(
        civil_date=_civil_or_start_date(payload, start_time) or instant.date(),
        source_platform=source.get("platform"),
        source_device=device.get("displayName"),
        **measurement,
    )


def remove_normalized_records(session: Session, raw_record_ids: list[str]) -> None:
    if raw_record_ids:
        for model in NORMALIZED_MODELS.values():
            _delete_normalized(session, model, raw_record_ids)


def _delete_normalized(
    session: Session,
    model: type[MetricInterval | MetricSample | SleepSession | Workout],
    raw_record_ids: list[str],
) -> None:
    session.execute(delete(model).where(model.raw_record_id.in_(raw_record_ids)))


def _normalize_measurement(
    session: Session,
    raw_record: RawHealthRecord,
    spec: DataTypeSpec,
    payload: dict[str, Any],
) -> None:
    measurement = _measurement(spec, payload)
    if measurement is None:
        return
    if spec.metric == HRV_METRIC:
        measurement["measurement_type"] = hrv_measurement(payload)[1]
    session.add(
        NORMALIZED_MODELS[spec.storage](
            user_id=raw_record.user_id,
            raw_record_id=raw_record.id,
            civil_date=raw_record.civil_date,
            source_platform=raw_record.source_platform,
            source_device=raw_record.source_device,
            **measurement,
        )
    )


def _measurement(spec: DataTypeSpec, payload: dict[str, Any]) -> dict[str, Any] | None:
    value = _metric_numeric_value(spec, payload)
    if spec.storage == "sample":
        timing = {"observed_at": _sample_time(payload)}
    else:
        start_time, end_time = _record_times(payload)
        timing = {"start_time": start_time, "end_time": end_time}
        is_duration = spec.metric == "time_in_heart_rate_zone"
        if value is None and is_duration and start_time is not None and end_time is not None:
            value = max(0.0, (end_time - start_time).total_seconds())
    if value is None or None in timing.values():
        return None
    milli_key, whole_key = MILLI_UNIT_KEYS.get(spec.metric, (None, None))
    if milli_key in payload and whole_key not in payload:
        value /= 1000
    return {"metric": spec.metric, "value": value, "unit": spec.unit, **timing}


def _metric_numeric_value(spec: DataTypeSpec, payload: dict[str, Any]) -> float | None:
    if spec.metric == HRV_METRIC:
        return hrv_measurement(payload)[0]
    if spec.metric == "skin_temperature_variation":
        nightly = _to_float(payload.get("nightlyTemperatureCelsius"))
        baseline = _to_float(payload.get("baselineTemperatureCelsius"))
        if nightly is None or baseline is None:
            return None
        return nightly - baseline
    return _extract_numeric_value(payload)


def _sleep_wake_date(session: Session, account: HealthConnection, payload: dict[str, Any]) -> date | None:
    interval = payload.get("interval") or {}
    civil_end = _parse_civil_date(interval.get("civilEndTime"))
    if civil_end is not None:
        return civil_end
    _, end_time = _record_times(payload)
    if end_time is None:
        return None
    offset = parse_utc_offset(interval.get("endUtcOffset"))
    if offset is not None:
        return end_time.astimezone(offset).date()
    return local_date_for_profile(get_or_create_profile(session, account.user_id), end_time)


def _refresh_sleep_date(
    session: Session,
    account: HealthConnection,
    raw_record: RawHealthRecord,
    payload: dict[str, Any],
) -> None:
    sleep = session.scalar(select(SleepSession).where(SleepSession.raw_record_id == raw_record.id))
    wake_date = _sleep_wake_date(session, account, payload)
    if sleep is not None and wake_date is not None:
        raw_record.civil_date = sleep.civil_date = wake_date
        sleep.is_main_sleep = _is_main_sleep(payload)


def _is_main_sleep(payload: dict[str, Any]) -> bool:
    metadata = payload.get("metadata") or {}
    return bool(metadata.get("mainSleep", metadata.get("main", False)))


def _normalize_sleep(
    session: Session,
    raw_record: RawHealthRecord,
    payload: dict[str, Any],
) -> None:
    if raw_record.start_time is None or raw_record.end_time is None:
        return
    summary = payload.get("summary") or {}
    session.add(
        SleepSession(
            user_id=raw_record.user_id,
            raw_record_id=raw_record.id,
            start_time=raw_record.start_time,
            end_time=raw_record.end_time,
            civil_date=raw_record.civil_date or raw_record.end_time.date(),
            minutes_asleep=_to_int(summary.get("minutesAsleep")),
            minutes_awake=_to_int(summary.get("minutesAwake")),
            minutes_in_sleep_period=_to_int(summary.get("minutesInSleepPeriod")),
            stages_summary=summary.get("stagesSummary") or [],
            stages=payload.get("stages") or [],
            is_main_sleep=_is_main_sleep(payload),
        )
    )


def _content_hash(payload: dict[str, Any]) -> str:
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _record_times(payload: dict[str, Any]) -> tuple[datetime | None, datetime | None]:
    interval = payload.get("interval") or {}
    start_time = _parse_datetime(interval.get("startTime"))
    end_time = _parse_datetime(interval.get("endTime"))
    return (
        start_time or _parse_civil_datetime(interval.get("civilStartTime")),
        end_time or _parse_civil_datetime(interval.get("civilEndTime")),
    )


def _civil_or_start_date(payload: dict[str, Any], start_time: datetime | None) -> date | None:
    return _record_civil_date(payload) or (start_time.date() if start_time else None)


def _sample_time(payload: dict[str, Any]) -> datetime | None:
    sample_time = payload.get("sampleTime") or payload.get("time") or {}
    if isinstance(sample_time, str):
        return _parse_datetime(sample_time)
    parsed = _parse_datetime(sample_time.get("physicalTime") or sample_time.get("time"))
    if parsed is not None:
        return parsed
    return _parse_civil_datetime(payload.get("civilTime") or payload.get("date"))


def _record_civil_date(payload: dict[str, Any]) -> date | None:
    interval = payload.get("interval") or {}
    for key in ("civilStartTime", "civilEndTime", "civilTime", "date"):
        value = interval.get(key) or payload.get(key)
        parsed = _parse_civil_date(value)
        if parsed:
            return parsed
    sample = payload.get("sampleTime") or {}
    if isinstance(sample, dict):
        return _parse_civil_date(sample.get("civilTime"))
    return None


def _parse_datetime(value: str | None) -> datetime | None:
    if not value:
        return None
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def _parse_civil_date(value: dict[str, Any] | None) -> date | None:
    if not isinstance(value, dict):
        return None
    date_value = value.get("date") or value
    try:
        return date(int(date_value["year"]), int(date_value["month"]), int(date_value["day"]))
    except (KeyError, TypeError, ValueError):
        return None


def _parse_civil_datetime(value: dict[str, Any] | None) -> datetime | None:
    parsed_date = _parse_civil_date(value)
    if parsed_date is None:
        return None
    time_value = _dict_or_empty(value.get("time"))
    try:
        parsed_time = time(
            int(time_value.get("hours") or 0),
            int(time_value.get("minutes") or 0),
            int(time_value.get("seconds") or 0),
        )
    except (TypeError, ValueError):
        parsed_time = time.min
    return datetime.combine(parsed_date, parsed_time)


def _dict_or_empty(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _extract_numeric_value(payload: dict[str, Any]) -> float | None:
    for key in NUMERIC_VALUE_KEYS:
        value = _to_float(payload[key]) if key in payload else None
        if value is not None:
            return value
    for key, value in payload.items():
        if key.lower().endswith(("time", "date")) or key in {"interval", "sampleTime", "metadata"}:
            continue
        if isinstance(value, (int, float, str)):
            parsed = _to_float(value)
            if parsed is not None:
                return parsed
        if isinstance(value, dict):
            parsed = _extract_numeric_value(value)
            if parsed is not None:
                return parsed
    return None


def _to_float(value: Any) -> float | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def _to_int(value: Any) -> int | None:
    parsed = _to_float(value)
    return int(parsed) if parsed is not None else None
