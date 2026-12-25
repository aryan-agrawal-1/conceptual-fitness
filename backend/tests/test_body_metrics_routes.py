from __future__ import annotations

from datetime import UTC, date, datetime, timedelta

from app.models import DailyScore, MetricSample, UserProfile, Workout
from tests.health_data import add_sample, moment


PROFILE = {"timezone": "UTC", "height_cm": 180, "sleep_target_minutes": 480}


def test_manual_body_metrics_update_creates_history_and_updates_profile(
    session, make_user, signed_in
) -> None:
    user = make_user()
    client = signed_in(user)

    response = client.post(
        "/body-metrics",
        json={
            "observed_at": "2026-06-19T08:00:00Z",
            "height_cm": 181,
            "weight_kg": 78.5,
        },
    )

    assert response.status_code == 200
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
        json={"observed_at": "2026-06-19T08:00:00Z", "height_cm": 181, "weight_kg": 78.5},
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

    response = signed_in(user).post("/body-metrics", json={"observed_at": "2026-06-19T08:00:00Z", "weight_kg": 78.5})

    assert response.status_code == 200
    assert session.query(DailyScore).filter_by(user_id=user.id, score_date=date(2026, 6, 19)).count() > 0


def test_manual_body_metrics_update_reuses_same_day_manual_sample(
    session, make_user, signed_in
) -> None:
    user = make_user()
    client = signed_in(user)

    first = client.post("/body-metrics", json={"observed_at": "2026-06-19T08:00:00Z", "weight_kg": 78.5})
    second = client.post("/body-metrics", json={"observed_at": "2026-06-19T08:00:00Z", "weight_kg": 79.2})

    assert first.status_code == 200
    assert second.status_code == 200
    samples = session.query(MetricSample).filter_by(user_id=user.id, metric="weight").all()
    assert len(samples) == 1
    assert samples[0].value == 79.2
    assert session.query(UserProfile).filter_by(user_id=user.id).one().weight_kg == 79.2


def test_backdated_manual_body_metric_does_not_replace_newer_current_value(
    session, make_user, signed_in
) -> None:
    user = make_user(profile={**PROFILE, "weight_kg": 80})
    add_sample(session, user, moment(date(2026, 6, 19), 8), 80, "weight", "kg")
    session.commit()
    client = signed_in(user)

    response = client.post("/body-metrics", json={"observed_at": "2026-06-01T08:00:00Z", "weight_kg": 82})

    assert response.status_code == 200
    assert session.query(UserProfile).filter_by(user_id=user.id).one().weight_kg == 80
    assert session.query(MetricSample).filter_by(user_id=user.id, metric="weight").count() == 2


def test_manual_body_metrics_update_requires_a_metric(make_user, signed_in) -> None:
    user = make_user()
    client = signed_in(user)

    response = client.post("/body-metrics", json={"observed_at": "2026-06-19T08:00:00Z"})

    assert response.status_code == 422
