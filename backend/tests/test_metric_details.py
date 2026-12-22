from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import event

from app.db.session import engine
from app.main import app
from app.models import (
    DailyBaseline,
    DailyScore,
    DailySummary,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
    ScoreStatus,
    SleepSession,
    User,
    UserProfile,
    Workout,
)
from app.services.scores import BASELINE_VERSION, SCORE_VERSIONS


def _user(session) -> User:
    user = User()
    session.add(user)
    session.flush()
    return user


def _dt(day: date, hour: int, minute: int = 0) -> datetime:
    return datetime.combine(day, time(hour, minute), tzinfo=UTC)


def test_metric_detail_returns_daily_points_trend_and_baseline(session, auth_headers) -> None:
    user = _user(session)
    start = date(2026, 6, 17)
    days = [start + timedelta(days=offset) for offset in range(3)]
    values = [50.0, 54.0, 58.0]
    for day, hrv in zip(days, values, strict=True):
        session.add(
            DailySummary(
                user_id=user.id,
                summary_date=day,
                heart_rate_variability=hrv,
                data_quality="strong",
            )
        )
        session.add(
            DailyBaseline(
                user_id=user.id,
                baseline_date=day,
                metric="heart_rate_variability",
                algorithm_version=BASELINE_VERSION,
                window_days=28,
                valid_day_count=20,
                mean_value=52.0,
                median_value=52.0,
                spread_value=3.0,
                lower_bound=46.0,
                upper_bound=58.0,
                confidence_phase="personalized",
            )
        )
    session.commit()

    response = TestClient(app).get(
        "/metrics/heart_rate_variability/detail",
        params={"start": days[0].isoformat(), "end": days[-1].isoformat()},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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
    user = _user(session)
    week_start = date(2026, 6, 15)
    previous_week_start = week_start - timedelta(days=7)
    for offset in range(7):
        day = previous_week_start + timedelta(days=offset)
        session.add(
            DailySummary(
                user_id=user.id,
                summary_date=day,
                heart_rate_variability=45.0,
                data_quality="strong",
            )
        )
    values = [50.0, 44.0, 52.0, 55.0, 61.0, None, 54.0]
    for offset, hrv in enumerate(values):
        day = week_start + timedelta(days=offset)
        session.add(
            DailySummary(
                user_id=user.id,
                summary_date=day,
                heart_rate_variability=hrv,
                data_quality="strong" if hrv is not None else "missing",
            )
        )
        session.add(
            DailyBaseline(
                user_id=user.id,
                baseline_date=day,
                metric="heart_rate_variability",
                algorithm_version=BASELINE_VERSION,
                window_days=28,
                valid_day_count=20,
                mean_value=52.0,
                median_value=52.0,
                spread_value=3.0,
                lower_bound=46.0,
                upper_bound=58.0,
                confidence_phase="personalized",
            )
        )
    session.commit()

    response = TestClient(app).get(
        "/metrics/heart_rate_variability/detail",
        params={"date": "2026-06-18", "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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
    user = _user(session)
    day = date(2026, 6, 15)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            heart_rate_variability=50.0,
            data_quality="strong",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/heart_rate_variability/detail",
        params={"date": day.isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary"]["previous_period_value"] is None
    assert payload["summary"]["trend"] == "unknown"
    assert payload["summary"]["absolute_change"] is None


def test_oxygen_saturation_metric_detail_uses_spo2_title(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 15)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            oxygen_saturation=97.0,
            data_quality="strong",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/oxygen_saturation/detail",
        params={"date": day.isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary"]["title"] == "Weekly SpO2"
    assert payload["metric"] == "oxygen_saturation"
    assert payload["unit"] == "percent"


def test_respiratory_rate_metric_detail_uses_readable_title(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 15)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            respiratory_rate=14.6,
            data_quality="strong",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/respiratory_rate/detail",
        params={"date": day.isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary"]["title"] == "Weekly Respiratory Rate"
    assert payload["metric"] == "respiratory_rate"
    assert payload["unit"] == "breaths_per_min"


def test_metrics_dashboard_summary_batches_metric_cards(session, auth_headers) -> None:
    user = _user(session)
    start = date(2026, 6, 17)
    days = [start + timedelta(days=offset) for offset in range(3)]
    for offset, day in enumerate(days):
        session.add(
            DailySummary(
                user_id=user.id,
                summary_date=day,
                steps=7000 + offset * 500,
                heart_rate_variability=50 + offset * 4,
                data_quality="strong",
            )
        )
        session.add(
            DailyBaseline(
                user_id=user.id,
                baseline_date=day,
                metric="heart_rate_variability",
                algorithm_version=BASELINE_VERSION,
                window_days=28,
                valid_day_count=20,
                mean_value=52.0,
                median_value=52.0,
                spread_value=3.0,
                lower_bound=46.0,
                upper_bound=58.0,
                confidence_phase="personalized",
            )
        )
    session.commit()

    response = TestClient(app).get(
        "/metrics/dashboard-summary",
        params={
            "metrics": "heart_rate_variability,steps",
            "date": days[-1].isoformat(),
            "window_days": 3,
        },
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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
    user = _user(session)

    response = TestClient(app).get(
        "/metrics/dashboard-summary",
        params={"date": "2026-06-19", "window_days": 3},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    assert list(response.json()["metrics"]) == [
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
    user = _user(session)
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
    session.add(
        MetricMinuteRollup(
            user_id=user.id,
            metric="heart_rate",
            bucket_start=_dt(day, 8, 0),
            civil_date=day,
            avg_value=80,
            min_value=80,
            max_value=80,
            sum_value=80,
            sample_count=1,
            unit="bpm",
        )
    )
    session.add(
        MetricMinuteRollup(
            user_id=user.id,
            metric="heart_rate",
            bucket_start=_dt(day, 8, 1),
            civil_date=day,
            avg_value=81,
            min_value=81,
            max_value=81,
            sum_value=81,
            sample_count=1,
            unit="bpm",
        )
    )
    session.add(
        MetricSample(
            user_id=user.id,
            metric="skin_temperature_variation",
            observed_at=_dt(day, 0),
            civil_date=day,
            value=0.42,
            unit="celsius",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/dashboard-summary",
        params={
            "metrics": "heart_rate,skin_temperature_variation",
            "date": day.isoformat(),
            "window_days": 1,
        },
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()["metrics"]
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
    user = _user(session)
    day = date(2026, 6, 19)
    for index, bpm in enumerate([60, 70, 80]):
        session.add(
            MetricSample(
                user_id=user.id,
                metric="heart_rate",
                observed_at=_dt(day, 8, index),
                civil_date=day,
                value=bpm,
                unit="bpm",
            )
        )
    session.commit()

    response = TestClient(app).get(
        "/metrics/heart_rate/detail",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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


def test_heart_rate_detail_includes_intraday_sleep_and_workout_drivers(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 19)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            sleep_minutes=405,
            data_quality="strong",
        )
    )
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
        session.add(
            MetricMinuteRollup(
                user_id=user.id,
                metric="heart_rate",
                bucket_start=_dt(day, 8, minute),
                civil_date=day,
                avg_value=bpm,
                min_value=bpm,
                max_value=bpm,
                sum_value=bpm,
                sample_count=1,
                unit="bpm",
            )
        )
    session.add(
        SleepSession(
            user_id=user.id,
            start_time=_dt(day, 0),
            end_time=_dt(day, 7),
            civil_date=day,
            minutes_asleep=405,
            minutes_in_sleep_period=420,
            is_main_sleep=True,
        )
    )
    workout = Workout(
        user_id=user.id,
        workout_type="run",
        start_time=_dt(day, 8),
        end_time=_dt(day, 9),
        civil_date=day,
        duration_seconds=3600,
        raw_summary={"heartRateZoneDurations": {"lightTime": 600, "vigorousTime": 1200}},
    )
    session.add(workout)
    session.commit()

    response = TestClient(app).get(
        "/metrics/heart_rate/detail",
        params={"date": day.isoformat(), "timeframe": "day"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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


def test_steps_metric_detail_includes_hourly_intraday_points(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 19)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            steps=1500,
            data_quality="strong",
        )
    )
    session.add(
        MetricHourlyRollup(
            user_id=user.id,
            metric="steps",
            bucket_start=_dt(day, 8),
            civil_date=day,
            avg_value=400,
            min_value=400,
            max_value=400,
            sum_value=400,
            sample_count=1,
            unit="count",
            source_platform="FITBIT",
        )
    )
    session.add(
        MetricHourlyRollup(
            user_id=user.id,
            metric="steps",
            bucket_start=_dt(day, 9),
            civil_date=day,
            avg_value=1100,
            min_value=1100,
            max_value=1100,
            sum_value=1100,
            sample_count=1,
            unit="count",
            source_platform="FITBIT",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/steps/detail",
        params={"date": day.isoformat(), "timeframe": "day"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary"]["primary_value"] == 1500.0
    assert payload["intraday"]["available"] is True
    assert payload["intraday"]["bucket"] == "hour"
    assert payload["intraday"]["retention_days"] == 90
    assert [point["value"] for point in payload["intraday"]["points"]] == [400.0, 1100.0]
    assert payload["intraday"]["points"][0]["source_platform"] == "FITBIT"


def test_total_calories_metric_detail_includes_hourly_intraday_points(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 19)
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            total_calories=330,
            data_quality="strong",
        )
    )
    session.add(
        MetricHourlyRollup(
            user_id=user.id,
            metric="total_calories",
            bucket_start=_dt(day, 8),
            civil_date=day,
            avg_value=120,
            min_value=120,
            max_value=120,
            sum_value=120,
            sample_count=1,
            unit="kcal",
            source_platform="FITBIT",
        )
    )
    session.add(
        MetricHourlyRollup(
            user_id=user.id,
            metric="total_calories",
            bucket_start=_dt(day, 9),
            civil_date=day,
            avg_value=210,
            min_value=210,
            max_value=210,
            sum_value=210,
            sample_count=1,
            unit="kcal",
            source_platform="FITBIT",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/total_calories/detail",
        params={"date": day.isoformat(), "timeframe": "day"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary"]["primary_value"] == 330.0
    assert payload["intraday"]["available"] is True
    assert payload["intraday"]["bucket"] == "hour"
    assert payload["intraday"]["retention_days"] == 90
    assert [point["value"] for point in payload["intraday"]["points"]] == [120.0, 210.0]


def test_metric_detail_prefers_fitbit_activity_interval_totals(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 19)
    session.add(
        MetricInterval(
            user_id=user.id,
            metric="distance",
            start_time=_dt(day, 8),
            end_time=_dt(day, 8, 30),
            civil_date=day,
            value=1609.344,
            unit="meters",
            source_platform="FITBIT",
        )
    )
    session.add(
        MetricInterval(
            user_id=user.id,
            metric="distance",
            start_time=_dt(day, 9),
            end_time=_dt(day, 9, 30),
            civil_date=day,
            value=3218.688,
            unit="meters",
            source_platform="HEALTH_KIT",
        )
    )
    session.commit()

    response = TestClient(app).get(
        "/metrics/distance/detail",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["current"] == {"date": "2026-06-19", "value": 1609.34, "unit": "meters"}
    assert payload["series"][0]["value"] == 1609.34


def test_metric_detail_handles_missing_data_and_unknown_metric(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 19)
    session.commit()
    client = TestClient(app)

    missing = client.get(
        "/metrics/vo2_max/detail",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )
    assert missing.status_code == 200
    payload = missing.json()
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

    unknown = client.get(
        "/metrics/sleep/detail",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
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
        start_time=_dt(day, 8, 0) + timedelta(seconds=30),
        end_time=_dt(day, 8, 10),
        civil_date=day,
        duration_seconds=570,
        raw_summary={},
    )
    session.add(workout)
    session.flush()
    for minute in range(10):
        session.add_all(
            [
                MetricMinuteRollup(
                    user_id=user.id,
                    metric=metric,
                    bucket_start=_dt(day, 8, minute),
                    civil_date=day,
                    avg_value=value,
                    sum_value=value,
                    sample_count=1,
                    unit=unit,
                )
                for metric, value, unit in (("heart_rate", 120.0 + minute, "bpm"), ("distance", 100.0, "meters"))
            ]
        )
    session.add_all(
        [
            DailySummary(user_id=user.id, summary_date=day, resting_heart_rate=60, data_quality="strong"),
            DailyBaseline(
                user_id=user.id,
                baseline_date=day,
                metric="strain_load",
                algorithm_version=BASELINE_VERSION,
                window_days=28,
                median_value=20.0,
            ),
            MetricSample(
                user_id=user.id,
                metric="heart_rate_variability",
                observed_at=_dt(day, 4),
                civil_date=day,
                value=50.0,
                unit="ms",
            ),
            SleepSession(
                user_id=user.id,
                start_time=_dt(day, 0),
                end_time=_dt(day, 7),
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
    user = _user(session)
    session.add(UserProfile(user_id=user.id, timezone="UTC"))
    headers = auth_headers(user)
    client = TestClient(app)
    last_day = date(2026, 6, 28)
    for offset in range(2):
        _add_active_day(session, user, last_day - timedelta(days=offset))
    session.commit()
    client.get(path, params={"date": last_day.isoformat()}, headers=headers)
    executed_statements.clear()
    assert client.get(path, params={"date": last_day.isoformat()}, headers=headers).status_code == 200
    short_history_count = len(executed_statements)

    for offset in range(2, 20):
        _add_active_day(session, user, last_day - timedelta(days=offset))
    session.commit()
    executed_statements.clear()
    assert client.get(path, params={"date": last_day.isoformat()}, headers=headers).status_code == 200

    assert len(executed_statements) == short_history_count
    assert short_history_count <= limit


def test_strain_detail_workouts_match_the_single_workout_payload(session, auth_headers) -> None:
    user = _user(session)
    days = [date(2026, 6, 20) + timedelta(days=offset) for offset in range(4)]
    for day in days:
        _add_active_day(session, user, day)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)

    contributors = client.get(
        "/strain/detail", params={"date": "2026-06-23", "timeframe": "month"}, headers=headers
    ).json()["contributors"]

    assert len(contributors) == 4
    for contributor in contributors:
        detail = client.get(f"/workouts/{contributor['id']}", headers=headers).json()
        assert contributor["heart_rate"] == detail["heart_rate"]
        assert contributor["heart_rate_zones"] == detail["heart_rate_zones"]
        assert contributor["distance_meters"] == detail["distance_meters"] == 950.0
        assert contributor["strain_load_points"] == detail["strain_load_points"] == 12.5


def test_workout_average_rounds_ties_from_the_exact_values(session, auth_headers) -> None:
    user = _user(session)
    day = date(2026, 6, 20)
    _add_active_day(session, user, day)
    session.flush()
    session.query(MetricMinuteRollup).filter_by(metric="heart_rate").delete()
    for minute, value in ((1, 100.0), (2, 100.0), (3, 100.0), (4, 100.5)):
        session.add(
            MetricMinuteRollup(
                user_id=user.id,
                metric="heart_rate",
                bucket_start=_dt(day, 8, minute),
                civil_date=day,
                avg_value=value,
                sample_count=1,
                unit="bpm",
            )
        )
    session.commit()

    workout = TestClient(app).get(
        "/workouts", params={"start": "2026-06-20", "end": "2026-06-20"}, headers=auth_headers(user)
    ).json()[0]

    assert workout["heart_rate"] == {
        "average_bpm": 100.12,
        "min_bpm": 100.0,
        "max_bpm": 100.5,
        "sample_count": 4,
    }
