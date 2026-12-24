from __future__ import annotations

from datetime import date, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import event

from app.db.session import engine
from app.main import app
from app.models import (
    DailyBaseline,
    DailyScore,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricMinuteRollup,
    ScoreStatus,
    SleepSession,
    User,
    UserProfile,
    Workout,
)
from app.services.scores import BASELINE_VERSION, SCORE_VERSIONS
from tests.health_data import (
    add_hrv_baseline,
    add_minute,
    add_sample,
    add_summary,
    add_user,
    days_from,
    get_payload,
    moment,
)


def test_metric_detail_returns_daily_points_trend_and_baseline(session, auth_headers) -> None:
    user = add_user(session)
    days = days_from(date(2026, 6, 17), 3)
    for day, hrv in zip(days, [50.0, 54.0, 58.0], strict=True):
        add_summary(session, user, day, heart_rate_variability=hrv)
        add_hrv_baseline(session, user, day)
    session.commit()

    payload = get_payload(
        auth_headers(user), "/metrics/heart_rate_variability/detail", start=days[0], end=days[-1]
    )

    assert payload["metric"] == "heart_rate_variability"
    assert payload["unit"] == "ms"
    assert payload["current"] == {"date": "2026-06-19", "value": 58.0, "unit": "ms"}
    assert payload["previous"] == {"date": "2026-06-18", "value": 54.0, "unit": "ms"}
    assert payload["trend"]["direction"] == "up"
    assert payload["trend"]["absolute_change"] == 4.0
    assert payload["trend"]["window_average"] == 54.0
    assert payload["baseline"] == {
        "value": 52.0,
        "lower_bound": 46.0,
        "upper_bound": 58.0,
        "comparison": "normal",
        "delta": 6.0,
        "confidence_phase": "personalized",
    }
    assert payload["data_quality"] == "strong"
    assert payload["higher_is_better"] is True
    assert [point["value"] for point in payload["series"]] == [50.0, 54.0, 58.0]
    assert {point["comparison"] for point in payload["series"]} == {"normal"}
    assert payload["chart"]["points"][0]["baseline_lower_bound"] == 46.0
    assert payload["summary"]["primary_value"] == 54.0


def test_hrv_metric_detail_accepts_timeframe_selector_payload(session, auth_headers) -> None:
    user = add_user(session)
    week_start = date(2026, 6, 15)
    for day in days_from(week_start - timedelta(days=7), 7):
        add_summary(session, user, day, heart_rate_variability=45.0)
    values = [50.0, 44.0, 52.0, 55.0, 61.0, None, 54.0]
    for day, hrv in zip(days_from(week_start, 7), values, strict=True):
        quality = "strong" if hrv is not None else "missing"
        add_summary(session, user, day, heart_rate_variability=hrv, data_quality=quality)
        add_hrv_baseline(session, user, day)
    session.commit()

    payload = get_payload(
        auth_headers(user),
        "/metrics/heart_rate_variability/detail",
        date="2026-06-18",
        timeframe="week",
    )

    assert payload["timeframe"] == "week"
    assert payload["range"] == {"start": "2026-06-15", "end": "2026-06-21"}
    assert payload["summary"]["primary_value"] == 52.67
    assert payload["summary"]["latest_value"] == 54.0
    assert payload["summary"]["previous_period_value"] == 45.0
    assert payload["summary"]["trend"] == "up"
    assert payload["summary"]["absolute_change"] == 7.67
    assert payload["summary"]["baseline_relation"] == "normal"
    assert payload["distribution"]["within_count"] == 4
    assert payload["distribution"]["below_count"] == 1
    assert payload["distribution"]["above_count"] == 1
    assert payload["distribution"]["missing_count"] == 1
    assert payload["chart"]["kind"] == "daily_hrv_baseline"
    assert payload["coverage"]["valid_days"] == 6


def test_hrv_metric_detail_handles_missing_previous_period(session, auth_headers) -> None:
    user = add_user(session)
    day = date(2026, 6, 15)
    add_summary(session, user, day, heart_rate_variability=50.0)
    session.commit()

    payload = get_payload(
        auth_headers(user), "/metrics/heart_rate_variability/detail", date=day, timeframe="week"
    )

    assert payload["summary"]["previous_period_value"] is None
    assert payload["summary"]["trend"] == "unknown"
    assert payload["summary"]["absolute_change"] is None


@pytest.mark.parametrize(
    ("metric", "value", "title", "unit"),
    [
        ("oxygen_saturation", 97.0, "Weekly SpO2", "percent"),
        ("respiratory_rate", 14.6, "Weekly Respiratory Rate", "breaths_per_min"),
    ],
)
def test_metric_detail_uses_readable_title(
    session, auth_headers, metric, value, title, unit
) -> None:
    user = add_user(session)
    day = date(2026, 6, 15)
    add_summary(session, user, day, **{metric: value})
    session.commit()

    payload = get_payload(
        auth_headers(user), f"/metrics/{metric}/detail", date=day, timeframe="week"
    )

    assert payload["summary"]["title"] == title
    assert payload["metric"] == metric
    assert payload["unit"] == unit


def test_metrics_dashboard_summary_batches_metric_cards(session, auth_headers) -> None:
    user = add_user(session)
    days = days_from(date(2026, 6, 17), 3)
    for offset, day in enumerate(days):
        add_summary(
            session, user, day, steps=7000 + offset * 500, heart_rate_variability=50 + offset * 4
        )
        add_hrv_baseline(session, user, day)
    session.commit()

    payload = get_payload(
        auth_headers(user),
        "/metrics/dashboard-summary",
        metrics="heart_rate_variability,steps",
        date=days[-1],
        window_days=3,
    )

    assert payload["date"] == "2026-06-19"
    assert set(payload["metrics"]) == {"heart_rate_variability", "steps"}
    assert payload["metrics"]["heart_rate_variability"]["current"] == {
        "date": "2026-06-19",
        "value": 58.0,
        "unit": "ms",
    }
    assert payload["metrics"]["heart_rate_variability"]["baseline"]["comparison"] == "normal"
    assert payload["metrics"]["heart_rate_variability"]["trend"]["absolute_change"] == 4.0
    assert payload["metrics"]["heart_rate_variability"]["preview_points"][-1] == {
        "date": "2026-06-19",
        "value": 58.0,
        "unit": "ms",
        "data_quality": "strong",
        "baseline_value": 52.0,
        "baseline_lower_bound": 46.0,
        "baseline_upper_bound": 58.0,
        "comparison": "normal",
    }
    assert payload["metrics"]["steps"]["current"]["value"] == 8000.0
    assert len(payload["metrics"]["steps"]["preview_points"]) == 3


def test_metrics_dashboard_summary_default_metric_order(session, auth_headers) -> None:
    user = add_user(session)

    payload = get_payload(
        auth_headers(user), "/metrics/dashboard-summary", date="2026-06-19", window_days=3
    )

    assert list(payload["metrics"]) == [
        "heart_rate_variability",
        "resting_heart_rate",
        "heart_rate",
        "skin_temperature_variation",
        "oxygen_saturation",
        "respiratory_rate",
        "vo2_max",
        "sleep",
        "steps",
        "total_calories",
        "distance",
    ]


def test_metrics_dashboard_summary_includes_heart_rate_and_skin_temperature(
    session,
    auth_headers,
) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    session.add(
        MetricDailyRollup(
            user_id=user.id,
            metric="heart_rate",
            civil_date=day,
            avg_value=72.5,
            min_value=51,
            max_value=154,
            sum_value=8700,
            sample_count=120,
            unit="bpm",
        )
    )
    add_minute(session, user, moment(day, 8, 0), 80)
    add_minute(session, user, moment(day, 8, 1), 81)
    add_sample(session, user, moment(day, 0), 0.42, "skin_temperature_variation", "celsius")
    session.commit()

    payload = get_payload(
        auth_headers(user),
        "/metrics/dashboard-summary",
        metrics="heart_rate,skin_temperature_variation",
        date=day,
        window_days=1,
    )["metrics"]

    assert payload["heart_rate"]["current"]["value"] == 81.0
    assert payload["heart_rate"]["current"]["unit"] == "bpm"
    assert [point["value"] for point in payload["heart_rate"]["preview_points"]] == [80.0, 81.0]
    assert payload["skin_temperature_variation"]["preview_points"][0]["baseline_value"] is None
    assert payload["heart_rate"]["current"]["date"].startswith("2026-06-19T08:01:00")
    assert payload["skin_temperature_variation"]["current"] == {
        "date": "2026-06-19",
        "value": 0.42,
        "unit": "celsius",
    }


def test_heart_rate_metric_detail_aggregates_daily_samples(session, auth_headers) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    for index, bpm in enumerate([60, 70, 80]):
        add_sample(session, user, moment(day, 8, index), bpm)
    session.commit()

    payload = get_payload(auth_headers(user), "/metrics/heart_rate/detail", start=day, end=day)

    assert payload["current"] == {"date": "2026-06-19", "value": 70.0, "unit": "bpm"}
    assert payload["series"] == [
        {
            "date": "2026-06-19",
            "value": 70.0,
            "unit": "bpm",
            "data_quality": "weak",
            "min_value": 60.0,
            "max_value": 80.0,
            "sample_count": 3,
            "baseline_value": None,
            "comparison": "unknown",
        }
    ]


def test_heart_rate_detail_includes_intraday_sleep_and_workout_drivers(
    session, auth_headers
) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    add_summary(session, user, day, sleep_minutes=405)
    session.add(
        MetricDailyRollup(
            user_id=user.id,
            metric="heart_rate",
            civil_date=day,
            avg_value=82.0,
            min_value=54.0,
            max_value=173.0,
            sample_count=3,
            unit="bpm",
        )
    )
    for minute, bpm in enumerate([70.0, 86.0, 124.0]):
        add_minute(session, user, moment(day, 8, minute), bpm)
    session.add(
        SleepSession(
            user_id=user.id,
            start_time=moment(day, 0),
            end_time=moment(day, 7),
            civil_date=day,
            minutes_asleep=405,
            minutes_in_sleep_period=420,
            is_main_sleep=True,
        )
    )
    workout = Workout(
        user_id=user.id,
        workout_type="run",
        start_time=moment(day, 8),
        end_time=moment(day, 9),
        civil_date=day,
        duration_seconds=3600,
        raw_summary={"heartRateZoneDurations": {"lightTime": 600, "vigorousTime": 1200}},
    )
    session.add(workout)
    session.commit()

    payload = get_payload(
        auth_headers(user), "/metrics/heart_rate/detail", date=day, timeframe="day"
    )

    assert payload["summary"]["primary_value"] == 82.0
    assert payload["series"][0]["sample_count"] == 3
    assert payload["series"][0]["min_value"] == 54.0
    assert payload["series"][0]["max_value"] == 173.0
    assert payload["intraday"]["available"] is True
    assert payload["intraday"]["retention_days"] == 14
    assert [point["value"] for point in payload["intraday"]["points"]] == [70.0, 86.0, 124.0]
    assert payload["drivers"]["sleep"]["sleep_minutes"] == 405
    assert payload["drivers"]["sleep"]["short_sleep_nights"] == 1
    assert payload["drivers"]["workouts"][0]["id"] == workout.id
    assert payload["zones"]["items"][0]["seconds"] == 600
    assert payload["zones"]["items"][2]["seconds"] == 1200


@pytest.mark.parametrize(
    ("metric", "unit", "total", "hourly_values"),
    [
        ("steps", "count", 1500, [400, 1100]),
        ("total_calories", "kcal", 330, [120, 210]),
    ],
)
def test_activity_metric_detail_includes_hourly_intraday_points(
    session, auth_headers, metric, unit, total, hourly_values
) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    add_summary(session, user, day, **{metric: total})
    for hour, value in enumerate(hourly_values, start=8):
        session.add(
            MetricHourlyRollup(
                user_id=user.id,
                metric=metric,
                bucket_start=moment(day, hour),
                civil_date=day,
                avg_value=value,
                min_value=value,
                max_value=value,
                sum_value=value,
                sample_count=1,
                unit=unit,
                source_platform="FITBIT",
            )
        )
    session.commit()

    payload = get_payload(
        auth_headers(user), f"/metrics/{metric}/detail", date=day, timeframe="day"
    )

    assert payload["summary"]["primary_value"] == total
    assert payload["intraday"]["available"] is True
    assert payload["intraday"]["bucket"] == "hour"
    assert payload["intraday"]["retention_days"] == 90
    assert [point["value"] for point in payload["intraday"]["points"]] == hourly_values
    assert payload["intraday"]["points"][0]["source_platform"] == "FITBIT"


def test_metric_detail_prefers_fitbit_activity_interval_totals(session, auth_headers) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    for hour, value, platform in ((8, 1609.344, "FITBIT"), (9, 3218.688, "HEALTH_KIT")):
        session.add(
            MetricInterval(
                user_id=user.id,
                metric="distance",
                start_time=moment(day, hour),
                end_time=moment(day, hour, 30),
                civil_date=day,
                value=value,
                unit="meters",
                source_platform=platform,
            )
        )
    session.commit()

    payload = get_payload(auth_headers(user), "/metrics/distance/detail", start=day, end=day)

    assert payload["current"] == {"date": "2026-06-19", "value": 1609.34, "unit": "meters"}
    assert payload["series"][0]["value"] == 1609.34


def test_metric_detail_handles_missing_data_and_unknown_metric(session, auth_headers) -> None:
    user = add_user(session)
    day = date(2026, 6, 19)
    session.commit()
    headers = auth_headers(user)

    payload = get_payload(headers, "/metrics/vo2_max/detail", start=day, end=day)

    assert payload["current"] is None
    assert payload["previous"] is None
    assert payload["baseline"] is None
    assert payload["data_quality"] == "missing"
    assert payload["trend"]["direction"] == "unknown"
    assert payload["series"] == [
        {
            "date": "2026-06-19",
            "value": None,
            "unit": "ml_per_kg_min",
            "data_quality": "missing",
            "baseline_value": None,
            "comparison": "unknown",
        }
    ]

    unknown = TestClient(app).get(
        "/metrics/sleep/detail", params={"start": day, "end": day}, headers=headers
    )
    assert unknown.status_code == 404


@pytest.fixture
def executed_statements():
    statements = []

    def record(connection, cursor, statement, parameters, context, executemany):
        statements.append(statement)

    event.listen(engine, "after_cursor_execute", record)
    yield statements
    event.remove(engine, "after_cursor_execute", record)


def _add_active_day(session, user: User, day: date) -> None:
    workout = Workout(
        user_id=user.id,
        workout_type="run",
        start_time=moment(day, 8, 0) + timedelta(seconds=30),
        end_time=moment(day, 8, 10),
        civil_date=day,
        duration_seconds=570,
        raw_summary={},
    )
    session.add(workout)
    session.flush()
    for minute in range(10):
        add_minute(session, user, moment(day, 8, minute), 120.0 + minute)
        add_minute(session, user, moment(day, 8, minute), 100.0, "distance", "meters")
    add_summary(session, user, day, resting_heart_rate=60)
    add_sample(session, user, moment(day, 4), 50.0, "heart_rate_variability", "ms")
    session.add_all(
        [
            DailyBaseline(
                user_id=user.id,
                baseline_date=day,
                metric="strain_load",
                algorithm_version=BASELINE_VERSION,
                window_days=28,
                median_value=20.0,
            ),
            SleepSession(
                user_id=user.id,
                start_time=moment(day, 0),
                end_time=moment(day, 7),
                civil_date=day,
                minutes_asleep=400,
                is_main_sleep=True,
            ),
        ]
    )
    for score_type, version in SCORE_VERSIONS.items():
        components = (
            {"workout_contributions": [{"workout_id": workout.id, "load_points": 12.5}]}
            if score_type == "strain"
            else {}
        )
        session.add(
            DailyScore(
                user_id=user.id,
                score_date=day,
                score_type=score_type,
                algorithm_version=version,
                value=40.0,
                value_unit="points",
                status=ScoreStatus.scored,
                components=components,
            )
        )


@pytest.mark.parametrize(
    ("path", "limit"),
    [
        ("/sleep/detail?timeframe=year", 6),
        ("/strain/detail?timeframe=year", 12),
        ("/metrics/heart_rate/detail?timeframe=year", 16),
        ("/metrics/heart_rate_variability/detail?timeframe=year", 6),
        ("/metrics/oxygen_saturation/detail?timeframe=year", 6),
        ("/dashboard/bundle?workout_limit=20", 24),
    ],
)
def test_query_count_does_not_grow_with_history(
    session, auth_headers, executed_statements, path, limit
) -> None:
    user = add_user(session)
    session.add(UserProfile(user_id=user.id, timezone="UTC"))
    headers = auth_headers(user)
    last_day = date(2026, 6, 28)
    for offset in range(2):
        _add_active_day(session, user, last_day - timedelta(days=offset))
    session.commit()
    get_payload(headers, path, date=last_day)
    executed_statements.clear()
    get_payload(headers, path, date=last_day)
    short_history_count = len(executed_statements)

    for offset in range(2, 20):
        _add_active_day(session, user, last_day - timedelta(days=offset))
    session.commit()
    executed_statements.clear()
    get_payload(headers, path, date=last_day)

    assert len(executed_statements) == short_history_count
    assert short_history_count <= limit


def test_strain_detail_workouts_match_the_single_workout_payload(session, auth_headers) -> None:
    user = add_user(session)
    for day in days_from(date(2026, 6, 20), 4):
        _add_active_day(session, user, day)
    session.commit()
    headers = auth_headers(user)

    contributors = get_payload(
        headers, "/strain/detail", date="2026-06-23", timeframe="month"
    )["contributors"]

    assert len(contributors) == 4
    for contributor in contributors:
        detail = get_payload(headers, f"/workouts/{contributor['id']}")
        assert contributor["heart_rate"] == detail["heart_rate"]
        assert contributor["heart_rate_zones"] == detail["heart_rate_zones"]
        assert contributor["distance_meters"] == detail["distance_meters"] == 950.0
        assert contributor["strain_load_points"] == detail["strain_load_points"] == 12.5


def test_workout_average_rounds_ties_from_the_exact_values(session, auth_headers) -> None:
    user = add_user(session)
    day = date(2026, 6, 20)
    _add_active_day(session, user, day)
    session.flush()
    session.query(MetricMinuteRollup).filter_by(metric="heart_rate").delete()
    for minute, value in ((1, 100.0), (2, 100.0), (3, 100.0), (4, 100.5)):
        add_minute(session, user, moment(day, 8, minute), value)
    session.commit()

    [workout] = get_payload(auth_headers(user), "/workouts", start=day, end=day)

    assert workout["heart_rate"] == {
        "average_bpm": 100.12,
        "min_bpm": 100.0,
        "max_bpm": 100.5,
        "sample_count": 4,
    }
