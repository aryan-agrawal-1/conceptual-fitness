"""Keeps one record of each Google reading that was saved again under a new device name or value.

The ids repeat the rules in app/services/normalization.py as they were in this release,
because a migration must keep working when that code changes.
"""
import hashlib
import json

import sqlalchemy as sa
from alembic import op

revision = "0038_unnamed_google_readings"
down_revision = "0037_nutrition_log_copies"
branch_labels = None
depends_on = None

BATCH_SIZE = 1000
DAILY_PAYLOADS = {
    "daily-resting-heart-rate": "dailyRestingHeartRate",
    "daily-heart-rate-variability": "dailyHeartRateVariability",
    "daily-heart-rate-zones": "dailyHeartRateZones",
    "daily-oxygen-saturation": "dailyOxygenSaturation",
    "daily-respiratory-rate": "dailyRespiratoryRate",
    "daily-vo2-max": "dailyVo2Max",
    "daily-sleep-temperature-derivations": "dailySleepTemperatureDerivations",
}
OTHER_TYPES = (
    "heart-rate-variability", "time-in-heart-rate-zone", "oxygen-saturation",
    "respiratory-rate-sleep-summary", "run-vo2-max", "active-zone-minutes",
    "blood-glucose", "weight", "height",
)

raw_records = sa.table(
    "raw_health_records", sa.column("id"), sa.column("connection_id"), sa.column("data_type"),
    sa.column("source_record_id"), sa.column("raw_json", sa.JSON()),
    sa.column("created_at", sa.DateTime(timezone=True)), sa.column("updated_at", sa.DateTime(timezone=True)),
)
measurements = [
    sa.table(name, sa.column("raw_record_id")) for name in ("metric_samples", "metric_intervals")
]


def upgrade() -> None:
    keep_one_record_of_each_reading(op.get_bind())


def downgrade() -> None:
    pass


def keep_one_record_of_each_reading(bind: sa.Connection) -> None:
    for data_type in (*DAILY_PAYLOADS, *OTHER_TYPES):
        new_ids, replaced = {}, []
        for record in bind.execute(
            sa.select(raw_records)
            .where(raw_records.c.data_type == data_type)
            .order_by(raw_records.c.updated_at.desc(), raw_records.c.created_at.desc(), raw_records.c.id)
        ):
            point = record.raw_json
            if point.get("name") or point.get("dataPointName"):
                continue
            reading = record.connection_id, unnamed_record_id(data_type, point)
            if reading in new_ids:
                replaced.append(record.id)
            else:
                new_ids[reading] = record.id
        for start in range(0, len(replaced), BATCH_SIZE):
            record_ids = replaced[start : start + BATCH_SIZE]
            for table in measurements:
                bind.execute(sa.delete(table).where(table.c.raw_record_id.in_(record_ids)))
            bind.execute(sa.delete(raw_records).where(raw_records.c.id.in_(record_ids)))
        if new_ids:
            bind.execute(
                sa.update(raw_records)
                .where(raw_records.c.id == sa.bindparam("record_id"))
                .values(source_record_id=sa.bindparam("new_id")),
                [{"record_id": record_id, "new_id": new_id} for (_, new_id), record_id in new_ids.items()],
            )


def unnamed_record_id(data_type: str, point: dict) -> str:
    source = as_dict(point.get("dataSource"))
    if data_type in DAILY_PAYLOADS:
        day = civil_date(as_dict(point.get(DAILY_PAYLOADS[data_type])))
        if day is not None:
            return f"{data_type}:{source.get('platform')}:{day}"
    device = {key: value for key, value in as_dict(source.get("device")).items() if key != "displayName"}
    unlabelled = point | {"dataSource": source | {"device": device}}
    encoded = json.dumps(unlabelled, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return f"{data_type}:{hashlib.sha256(encoded).hexdigest()}"


def civil_date(payload: dict) -> str | None:
    interval = as_dict(payload.get("interval"))
    sample = as_dict(payload.get("sampleTime"))
    keys = ("civilStartTime", "civilEndTime", "civilTime", "date")
    for value in (*(interval.get(key) or payload.get(key) for key in keys), sample.get("civilTime")):
        value = as_dict(value)
        day = as_dict(value.get("date")) or value
        if {"year", "month", "day"} <= day.keys():
            return f"{int(day['year']):04}-{int(day['month']):02}-{int(day['day']):02}"
    return None


def as_dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}
