from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta

from fastapi.testclient import TestClient

from app.main import app
from app.models import (
    DailyBaseline,
    DailySummary,
    MetricMinuteRollup,
    MetricSample,
    User,
    UserProfile,
)
from app.services.score_data import BASELINE_VERSION


def moment(day: date, hour: int, minute: int = 0) -> datetime:
    return datetime.combine(day, time(hour, minute), tzinfo=UTC)


def days_from(start: date, count: int) -> list[date]:
    return [start + timedelta(days=offset) for offset in range(count)]


def add_user(session) -> User:
    user = User()
    session.add(user)
    session.flush()
    return user


def add_user_with_profile(session) -> User:
    user = add_user(session)
    session.add(
        UserProfile(user_id=user.id, timezone="UTC", birth_year=1990, sleep_target_minutes=480)
    )
    session.flush()
    return user


def add_summary(session, user: User, day: date, *, data_quality: str = "strong", **values) -> None:
    session.add(
        DailySummary(user_id=user.id, summary_date=day, data_quality=data_quality, **values)
    )


def add_hrv_baseline(session, user: User, day: date) -> None:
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


def add_sample(
    session,
    user: User,
    observed_at: datetime,
    value: float,
    metric: str = "heart_rate",
    unit: str = "bpm",
    **fields,
) -> None:
    session.add(
        MetricSample(
            user_id=user.id,
            metric=metric,
            observed_at=observed_at,
            civil_date=observed_at.date(),
            value=value,
            unit=unit,
            **fields,
        )
    )
    session.flush()


def add_minute(
    session,
    user: User,
    bucket_start: datetime,
    value: float,
    metric: str = "heart_rate",
    unit: str = "bpm",
) -> None:
    session.add(
        MetricMinuteRollup(
            user_id=user.id,
            metric=metric,
            bucket_start=bucket_start,
            civil_date=bucket_start.date(),
            avg_value=value,
            min_value=value,
            max_value=value,
            sum_value=value,
            sample_count=1,
            unit=unit,
        )
    )


def get_payload(headers: dict[str, str], path: str, **params):
    response = TestClient(app).get(path, params=params, headers=headers)
    assert response.status_code == 200
    return response.json()
