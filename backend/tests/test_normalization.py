from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta

import pytest
from sqlalchemy import select

from app.models import (
    DailySummary,
    HealthConnection,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    User,
    UserProfile,
)
from app.services.metric_rollups import (
    ACTIVITY_HOURLY_RETENTION_DAYS,
    HighVolumeRecord,
    cleanup_high_volume_storage,
    replace_high_volume_rollups,
)
from app.services.normalization import (
    _content_hash,
    high_volume_records_for_points,
    upsert_raw_and_normalized,
)
from app.services.summaries import rebuild_daily_summaries
from tests.google_points import civil, interval, sample_time

DAY = date(2026, 6, 15)
ACTIVITY_TOTALS = (
    ("steps", "count", 1200, 800),
    ("distance", "meters", 1500, 1000),
    ("active_calories", "kcal", 220, 110),
    ("total_calories", "kcal", 2300, 1900),
)


@pytest.fixture
def account(session) -> HealthConnection:
    user = User()
    session.add(user)
    session.flush()
    account = HealthConnection(
        user_id=user.id,
        external_user_id="health-id",
        external_legacy_user_id="legacy-id",
        granted_scopes=[],
    )
    session.add(account)
    session.flush()
    return account


@pytest.fixture
def ingest(session, account):
    def store(data_type: str, payload_key: str, payload: dict, **fields) -> RawHealthRecord:
        point = {
            "name": f"users/me/dataTypes/{data_type}/dataPoints/1",
            "dataSource": {"platform": "FITBIT"},
            payload_key: payload,
        } | fields
        raw = upsert_raw_and_normalized(
            session, account=account, data_type=data_type, data_point=point
        )
        session.flush()
        return raw

    return store


def rebuilt_summary(session, account: HealthConnection) -> DailySummary:
    rebuild_daily_summaries(session, user_id=account.user_id, start=DAY, end=DAY)
    session.commit()
    return session.scalar(select(DailySummary))


def only(session, model):
    rows = session.scalars(select(model)).all()
    assert len(rows) == 1
    return rows[0]


def at(hour: int, minute: int = 0) -> datetime:
    return datetime(DAY.year, DAY.month, DAY.day, hour, minute, tzinfo=UTC)


def activity_record(metric, unit, value, platform, start, end) -> HighVolumeRecord:
    return HighVolumeRecord(
        data_type=metric,
        metric=metric,
        value=value,
        unit=unit,
        source_platform=platform,
        source_device=None,
        civil_date=DAY,
        start_time=start,
        end_time=end,
    )


def assert_fitbit_totals(summary: DailySummary) -> None:
    assert summary.steps == 1200
    assert summary.distance_meters == 1500
    assert summary.active_calories == 220
    assert summary.total_calories == 2300


def test_normalizes_interval_and_rebuilds_daily_summary(session, account, ingest) -> None:
    source = {"platform": "FITBIT", "device": {"displayName": "Charge 6"}}
    for _ in range(2):
        ingest(
            "steps",
            "steps",
            {"interval": interval(DAY, "08:00:00", "08:05:00"), "count": "320"},
            dataSource=source,
        )

    summary = rebuilt_summary(session, account)

    stored = only(session, MetricInterval)
    assert stored.value == 320
    assert stored.source_device == "Charge 6"
    assert summary.steps == 320
    assert summary.data_quality == "weak"


def test_normalizes_sample_and_sleep(session, account, ingest) -> None:
    ingest(
        "daily-heart-rate-variability",
        "dailyHeartRateVariability",
        {
            "sampleTime": sample_time(DAY, "06:00:00"),
            "averageHeartRateVariabilityMilliseconds": "56",
        },
    )
    ingest(
        "sleep",
        "sleep",
        {
            "interval": {
                "startTime": "2026-06-14T22:30:00Z",
                "endTime": "2026-06-15T06:30:00Z",
                "civilEndTime": civil(DAY),
            },
            "summary": {
                "minutesAsleep": "430",
                "minutesAwake": "50",
                "minutesInSleepPeriod": "480",
                "stagesSummary": [{"type": "REM", "minutes": "90"}],
            },
            "metadata": {"main": True},
            "stages": [],
        },
    )

    summary = rebuilt_summary(session, account)

    sample = only(session, MetricSample)
    assert sample.metric == "heart_rate_variability"
    assert sample.value == 56
    sleep = only(session, SleepSession)
    assert sleep.minutes_asleep == 430
    assert sleep.is_main_sleep is True
    assert summary.heart_rate_variability == 56
    assert summary.sleep_minutes == 430


def test_upsert_merges_legacy_hash_record_when_data_point_name_exists(session, account) -> None:
    data_point = {
        "dataPointName": "users/me/dataTypes/sleep/dataPoints/legacy-1",
        "sleep": {
            "interval": {
                "startTime": "2026-06-14T22:30:00Z",
                "endTime": "2026-06-15T06:30:00Z",
                "civilEndTime": civil(DAY),
            },
            "summary": {"minutesAsleep": "430"},
            "metadata": {},
            "stages": [],
        },
    }
    raw_hash = _content_hash(data_point)
    session.add(
        RawHealthRecord(
            user_id=account.user_id,
            connection_id=account.id,
            data_type="sleep",
            source_record_id=f"sleep:{raw_hash}",
            raw_json=data_point,
            content_hash=raw_hash,
        )
    )
    session.flush()

    upsert_raw_and_normalized(session, account=account, data_type="sleep", data_point=data_point)
    session.commit()

    assert only(session, RawHealthRecord).source_record_id == data_point["dataPointName"]
    assert only(session, SleepSession).minutes_asleep == 430


def test_normalizes_reconciled_heart_rate_with_data_point_name(session, account) -> None:
    data_point = {
        "dataPointName": "users/me/dataTypes/heart-rate/dataPoints/reconciled-1",
        "heartRate": {"sampleTime": sample_time(DAY, "12:00:00"), "beatsPerMinute": "74"},
    }

    for _ in range(2):
        upsert_raw_and_normalized(
            session, account=account, data_type="heart-rate", data_point=data_point
        )
    session.commit()

    assert only(session, RawHealthRecord).source_record_id == data_point["dataPointName"]
    sample = only(session, MetricSample)
    assert sample.metric == "heart_rate"
    assert sample.value == 74


def test_normalizes_daily_resting_heart_rate_date_sample(session, account, ingest) -> None:
    ingest(
        "daily-resting-heart-rate",
        "dailyRestingHeartRate",
        {**civil(DAY), "beatsPerMinute": "57"},
    )

    summary = rebuilt_summary(session, account)

    sample = only(session, MetricSample)
    assert sample.metric == "resting_heart_rate"
    assert sample.observed_at.date() == DAY
    assert sample.civil_date == DAY
    assert sample.value == 57
    assert summary.resting_heart_rate == 57


def test_normalizes_time_in_heart_rate_zone_interval_duration(session, ingest) -> None:
    ingest(
        "time-in-heart-rate-zone",
        "timeInHeartRateZone",
        {"interval": interval(DAY, "08:00:00", "08:20:00"), "heartRateZoneType": "VIGOROUS"},
    )

    stored = only(session, MetricInterval)
    assert stored.metric == "time_in_heart_rate_zone"
    assert stored.value == 1200
    assert stored.unit == "seconds"


@pytest.mark.parametrize(
    ("data_type", "payload_key"),
    [
        ("steps", "steps"),
        ("distance", "distance"),
        ("active-energy-burned", "activeEnergyBurned"),
        ("total-calories", "totalCalories"),
        ("active-zone-minutes", "activeZoneMinutes"),
    ],
)
def test_interval_without_a_value_is_not_stored_as_its_duration(
    session, ingest, data_type, payload_key
) -> None:
    payload = {"interval": interval(DAY, "08:00:00", "09:00:00")}
    point = {"dataSource": {"platform": "FITBIT"}, payload_key: payload}

    ingest(data_type, payload_key, payload)

    assert session.scalars(select(MetricInterval)).all() == []
    assert high_volume_records_for_points(data_type=data_type, points=[point]) == []


def test_normalizes_daily_rollup_interval(session, account, ingest) -> None:
    end_of_day = {"hours": 23, "minutes": 59, "seconds": 59}
    ingest(
        "total-calories",
        "totalCalories",
        {
            "interval": {
                "civilStartTime": {**civil(DAY), "time": {}},
                "civilEndTime": {**civil(DAY), "time": end_of_day},
            },
            "kcalSum": 2210.5,
        },
    )

    summary = rebuilt_summary(session, account)

    stored = only(session, MetricInterval)
    assert stored.metric == "total_calories"
    assert stored.civil_date == DAY
    assert stored.value == 2210.5
    assert summary.total_calories == 2210.5


def test_normalizes_distance_millimeters_to_meters(session, account, ingest) -> None:
    ingest(
        "distance",
        "distance",
        {"interval": interval(DAY, "08:00:00", "08:05:00"), "millimeters": "123456"},
        dataSource={"platform": "HEALTH_KIT"},
    )

    summary = rebuilt_summary(session, account)

    stored = only(session, MetricInterval)
    assert stored.metric == "distance"
    assert stored.value == 123.456
    assert stored.unit == "meters"
    assert summary.distance_meters == 123.456


def test_daily_summary_prefers_fitbit_activity_totals(session, account) -> None:
    for metric, unit, fitbit_value, healthkit_value in ACTIVITY_TOTALS:
        for platform, value in (("FITBIT", fitbit_value), ("HEALTH_KIT", healthkit_value)):
            session.add(
                MetricInterval(
                    user_id=account.user_id,
                    metric=metric,
                    start_time=at(8),
                    end_time=at(8),
                    civil_date=DAY,
                    value=value,
                    unit=unit,
                    source_platform=platform,
                )
            )

    assert_fitbit_totals(rebuilt_summary(session, account))


def test_high_volume_daily_rollups_prefer_fitbit_activity_totals(session, account) -> None:
    start, end = at(8), at(8, 5)
    for metric, unit, fitbit_value, healthkit_value in ACTIVITY_TOTALS:
        replace_high_volume_rollups(
            session,
            account=account,
            metric=metric,
            records=[
                activity_record(metric, unit, fitbit_value, "FITBIT", start, end),
                activity_record(metric, unit, healthkit_value, "HEALTH_KIT", start, end),
            ],
            range_start=start,
            range_end=end,
        )

    summary = rebuilt_summary(session, account)

    rollups = {row.metric: row.sum_value for row in session.scalars(select(MetricDailyRollup))}
    assert rollups == {metric: fitbit_value for metric, _, fitbit_value, _ in ACTIVITY_TOTALS}
    assert_fitbit_totals(summary)


def test_total_calories_high_volume_rollups_store_hourly_buckets_with_source_priority(
    session, account
) -> None:
    replace_high_volume_rollups(
        session,
        account=account,
        metric="total_calories",
        records=[
            activity_record("total_calories", "kcal", 1200, "FITBIT", at(8, 30), at(10, 30)),
            activity_record("total_calories", "kcal", 800, "HEALTH_KIT", at(8, 30), at(10, 30)),
            activity_record("total_calories", "kcal", 200, "HEALTH_KIT", at(11), at(12)),
        ],
        range_start=at(0),
        range_end=at(0) + timedelta(days=1),
    )
    session.commit()

    hourly = session.scalars(select(MetricHourlyRollup).order_by(MetricHourlyRollup.bucket_start))
    assert [(row.bucket_start.hour, row.sum_value, row.source_platform) for row in hourly] == [
        (8, 300, "FITBIT"),
        (9, 600, "FITBIT"),
        (10, 300, "FITBIT"),
        (11, 200, "HEALTH_KIT"),
    ]
    assert only(session, MetricDailyRollup).sum_value == 1400


def test_cleanup_high_volume_storage_retains_recent_hourly_activity_rollups(
    session, account
) -> None:
    kept_day = DAY - timedelta(days=ACTIVITY_HOURLY_RETENTION_DAYS)
    for metric, day in (
        ("steps", kept_day - timedelta(days=1)),
        ("steps", kept_day),
        ("distance", DAY),
        ("active_calories", DAY),
        ("total_calories", DAY),
    ):
        session.add(
            MetricHourlyRollup(
                user_id=account.user_id,
                metric=metric,
                bucket_start=datetime.combine(day, time.min, tzinfo=UTC),
                civil_date=day,
                sum_value=100,
                sample_count=1,
                unit="count",
            )
        )
    session.commit()

    counts = cleanup_high_volume_storage(session, today=DAY)
    session.commit()

    remaining = session.scalars(
        select(MetricHourlyRollup).order_by(MetricHourlyRollup.metric, MetricHourlyRollup.civil_date)
    )
    assert counts["metric_hourly_rollups"] == 2
    assert [(row.metric, row.civil_date) for row in remaining] == [
        ("distance", DAY),
        ("steps", kept_day),
        ("total_calories", DAY),
    ]


def test_daily_summary_prefers_daily_derived_samples(session, account) -> None:
    for data_type, value in (("oxygen-saturation", 50), ("daily-oxygen-saturation", 96.4)):
        raw = RawHealthRecord(
            user_id=account.user_id,
            connection_id=account.id,
            data_type=data_type,
            source_record_id=data_type,
            civil_date=DAY,
            raw_json={},
            content_hash=data_type,
        )
        session.add(raw)
        session.flush()
        session.add(
            MetricSample(
                user_id=account.user_id,
                raw_record_id=raw.id,
                metric="oxygen_saturation",
                observed_at=at(1),
                civil_date=DAY,
                value=value,
                unit="percent",
            )
        )

    assert rebuilt_summary(session, account).oxygen_saturation == 96.4


def test_unchanged_raw_record_with_missing_normalized_row_is_rebuilt(session, ingest) -> None:
    payload = {
        **civil(DAY),
        "averagePercentage": 96.6,
        "lowerBoundPercentage": 94,
        "upperBoundPercentage": 100,
    }
    ingest("daily-oxygen-saturation", "dailyOxygenSaturation", payload)
    session.delete(only(session, MetricSample))
    session.flush()

    ingest("daily-oxygen-saturation", "dailyOxygenSaturation", payload)

    assert only(session, MetricSample).value == 96.6


def test_normalizes_skin_temperature_variation_from_daily_derivation(session, ingest) -> None:
    ingest(
        "daily-sleep-temperature-derivations",
        "dailySleepTemperatureDerivations",
        {
            **civil(DAY),
            "nightlyTemperatureCelsius": 34.5008,
            "baselineTemperatureCelsius": 34.39593679458238,
            "relativeNightlyStddev30dCelsius": 0.7109127654436406,
        },
    )

    sample = only(session, MetricSample)
    assert sample.metric == "skin_temperature_variation"
    assert sample.civil_date == DAY
    assert sample.observed_at.date() == DAY
    assert sample.value == 34.5008 - 34.39593679458238
    assert sample.unit == "celsius"


def test_normalizes_body_metrics_and_updates_profile(session, account, ingest) -> None:
    session.add(UserProfile(user_id=account.user_id, timezone="UTC", sleep_target_minutes=480))
    ingest(
        "height",
        "height",
        {"sampleTime": sample_time(DAY, "08:00:00"), "heightMillimeters": "1810"},
    )
    ingest(
        "weight",
        "weight",
        {"sampleTime": sample_time(DAY, "08:05:00"), "weightKilograms": "78.5"},
    )

    rebuilt_summary(session, account)

    samples = session.scalars(select(MetricSample).order_by(MetricSample.metric))
    assert [(sample.metric, sample.value, sample.unit) for sample in samples] == [
        ("height", 1.81, "meters"),
        ("weight", 78.5, "kg"),
    ]
    profile = only(session, UserProfile)
    assert profile.height_cm == 181
    assert profile.weight_kg == 78.5


def test_sleep_uses_local_wake_date_and_repairs_unchanged_records(session, account, ingest) -> None:
    session.add(UserProfile(user_id=account.user_id, timezone="Europe/London"))
    payload = {
        "interval": {
            "startTime": "2026-09-08T20:00:00Z",
            "endTime": "2026-09-08T23:30:00Z",
            "endUtcOffset": "3600s",
        },
        "metadata": {"mainSleep": True},
        "summary": {"minutesAsleep": "200"},
    }
    raw = ingest("sleep", "sleep", payload)
    sleep = only(session, SleepSession)
    assert sleep.civil_date == raw.civil_date == date(2026, 9, 9)
    assert sleep.is_main_sleep
    sleep_id = sleep.id
    raw.civil_date = sleep.civil_date = date(2026, 9, 8)
    sleep.is_main_sleep = False
    session.flush()
    ingest("sleep", "sleep", payload)
    assert sleep.id == sleep_id
    assert sleep.civil_date == raw.civil_date == date(2026, 9, 9)
    assert sleep.is_main_sleep
    del payload["interval"]["endUtcOffset"]
    ingest("sleep", "sleep", payload)
    session.expire_all()
    assert only(session, SleepSession).civil_date == date(2026, 9, 9)
