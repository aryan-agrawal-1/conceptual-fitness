from __future__ import annotations

from datetime import UTC, date, datetime, timedelta

from app.models import DailyScore, MetricSample, UserProfile, Workout


PROFILE = {"timezone": "UTC", "height_cm": 180, "sleep_target_minutes": 480}


def _sample(user, metric: str, day: date, value: float, unit: str, **fields) -> MetricSample:
    return MetricSample(
        user_id=user.id,
        metric=metric,
        observed_at=datetime(day.year, day.month, day.day, 8, tzinfo=UTC),
        civil_date=day,
        value=value,
        unit=unit,
        **fields,
    )


def test_body_metrics_returns_profile_values_and_bmi(make_user, signed_in) -> None:
    user = make_user(profile={**PROFILE, "weight_kg": 81})
    client = signed_in(user)

    response = client.get("/body-metrics")

    assert response.status_code == 200
    payload = response.json()
    assert payload["height_cm"] == 180
    assert payload["weight_kg"] == 81
    assert payload["bmi"] == 25.0
    assert payload["samples"] == []
    assert payload["bmi_history"] == []


def test_body_metrics_returns_synced_history(session, make_user, signed_in) -> None:
    user = make_user(profile={**PROFILE, "weight_kg": 81})
    session.add(_sample(user, "height", date(2026, 6, 1), 1.82, "meters"))
    session.add(_sample(user, "weight", date(2026, 6, 15), 79.5, "kg"))
    session.commit()
    client = signed_in(user)

    response = client.get("/body-metrics", params={"start": "2026-06-01", "end": "2026-06-30"})

    assert response.status_code == 200
    payload = response.json()
    assert payload["height_cm"] == 182
    assert payload["weight_kg"] == 79.5
    assert payload["bmi"] == 24.0
    assert payload["samples"] == [
        {
            "metric": "height",
            "observed_at": "2026-06-01T08:00:00",
            "date": "2026-06-01",
            "value": 182.0,
            "unit": "cm",
            "source_platform": None,
            "source_device": None,
        },
        {
            "metric": "weight",
            "observed_at": "2026-06-15T08:00:00",
            "date": "2026-06-15",
            "value": 79.5,
            "unit": "kg",
            "source_platform": None,
            "source_device": None,
        },
    ]
    assert payload["bmi_history"] == [
        {
            "observed_at": "2026-06-15T08:00:00",
            "date": "2026-06-15",
            "bmi": 24.0,
            "weight_kg": 79.5,
            "height_cm": 182.0,
        }
    ]


def test_manual_body_metrics_update_creates_history_and_updates_profile(
    session, make_user, signed_in
) -> None:
    user = make_user()
    client = signed_in(user)

    response = client.post(
        "/body-metrics",
        json={
            "date": "2026-06-19",
            "height_cm": 181,
            "weight_kg": 78.5,
        },
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["height_cm"] == 181
    assert payload["weight_kg"] == 78.5
    assert payload["bmi"] == 24.0
    assert [
        (sample.metric, sample.value, sample.unit, sample.source_platform)
        for sample in session.query(MetricSample).order_by(MetricSample.metric).all()
    ] == [
        ("height", 1.81, "meters", "manual"),
        ("weight", 78.5, "kg", "manual"),
    ]
    profile = session.query(UserProfile).filter_by(user_id=user.id).one()
    assert profile.height_cm == 181
    assert profile.weight_kg == 78.5


def test_manual_body_metrics_update_skips_scores_without_a_workout(session, make_user, signed_in):
    user = make_user()

    response = signed_in(user).post(
        "/body-metrics",
        json={"date": "2026-06-19", "height_cm": 181, "weight_kg": 78.5},
    )

    assert response.status_code == 200
    assert session.query(DailyScore).filter_by(user_id=user.id).count() == 0


def test_manual_weight_update_rebuilds_scores_for_a_workout_day(session, make_user, signed_in):
    user = make_user()
    start = datetime(2026, 6, 19, 17, 0, tzinfo=UTC)
    session.add(
        Workout(
            user_id=user.id,
            workout_type="strength",
            start_time=start,
            end_time=start + timedelta(minutes=30),
            civil_date=start.date(),
            duration_seconds=1800,
            origin="manual",
            status="completed",
            raw_summary={},
        )
    )
    session.commit()

    response = signed_in(user).post("/body-metrics", json={"date": "2026-06-19", "weight_kg": 78.5})

    assert response.status_code == 200
    assert session.query(DailyScore).filter_by(user_id=user.id, score_date=date(2026, 6, 19)).count() > 0


def test_manual_body_metrics_update_reuses_same_day_manual_sample(
    session, make_user, signed_in
) -> None:
    user = make_user()
    client = signed_in(user)

    first = client.post("/body-metrics", json={"date": "2026-06-19", "weight_kg": 78.5})
    second = client.post("/body-metrics", json={"date": "2026-06-19", "weight_kg": 79.2})

    assert first.status_code == 200
    assert second.status_code == 200
    samples = session.query(MetricSample).filter_by(user_id=user.id, metric="weight").all()
    assert len(samples) == 1
    assert samples[0].value == 79.2
    assert second.json()["weight_kg"] == 79.2


def test_backdated_manual_body_metric_does_not_replace_newer_current_value(
    session, make_user, signed_in
) -> None:
    user = make_user(profile={**PROFILE, "weight_kg": 80})
    session.add(_sample(user, "weight", date(2026, 6, 19), 80, "kg", source_platform="FITBIT"))
    session.commit()
    client = signed_in(user)

    response = client.post("/body-metrics", json={"date": "2026-06-01", "weight_kg": 82})

    assert response.status_code == 200
    payload = response.json()
    assert payload["weight_kg"] == 80
    assert session.query(UserProfile).filter_by(user_id=user.id).one().weight_kg == 80
    assert session.query(MetricSample).filter_by(user_id=user.id, metric="weight").count() == 2


def test_manual_body_metrics_update_requires_a_metric(make_user, signed_in) -> None:
    user = make_user()
    client = signed_in(user)

    response = client.post("/body-metrics", json={"date": "2026-06-19"})

    assert response.status_code == 422
