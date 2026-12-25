from __future__ import annotations

from datetime import date, datetime
from typing import Literal

from fastapi import APIRouter
from pydantic import BaseModel, Field, model_validator
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.core.security import utcnow
from app.models import MetricSample, Workout
from app.services.body_metrics import preferred_body_sample
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.scores import rebuild_after_health_edit


router = APIRouter(prefix="/body-metrics", tags=["body-metrics"])


class ManualBodyMetricsUpdate(BaseModel):
    observed_at: datetime | None = None
    height_cm: float | None = Field(default=None, gt=0, le=260)
    weight_kg: float | None = Field(default=None, gt=0, le=700)

    @model_validator(mode="after")
    def require_metric(self) -> ManualBodyMetricsUpdate:
        if self.height_cm is None and self.weight_kg is None:
            raise ValueError("Provide height_cm, weight_kg, or both")
        return self


@router.post("")
def update_body_metrics(
    payload: ManualBodyMetricsUpdate,
    session: DbSession,
    user: CurrentUser,
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    observed_at = payload.observed_at or utcnow()
    civil_date = local_date_for_profile(profile, observed_at)
    for metric, column, value, unit, scale in (
        ("height", "height_cm", payload.height_cm, "meters", 100),
        ("weight", "weight_kg", payload.weight_kg, "kg", 1),
    ):
        if value is None:
            continue
        sample = _upsert_manual_sample(
            session,
            user_id=user.id,
            metric=metric,
            observed_at=observed_at,
            civil_date=civil_date,
            value=value / scale,
            unit=unit,
        )
        if preferred_body_sample(session, user_id=user.id, metric=metric, preference=None) == sample:
            setattr(profile, column, value)
            setattr(profile, f"{metric}_source_preference", "manual")
    session.add(profile)
    rebuild_after_health_edit(
        session,
        user_id=user.id,
        days={civil_date},
        include_scores=payload.weight_kg is not None and _has_workout(session, user.id, civil_date),
    )
    session.commit()
    return {}


def _has_workout(session, user_id, day):
    return session.scalar(
        select(Workout.id).where(Workout.user_id == user_id, Workout.civil_date == day).limit(1)
    ) is not None


def _upsert_manual_sample(
    session: DbSession,
    *,
    user_id: str,
    metric: Literal["height", "weight"],
    observed_at: datetime,
    civil_date: date,
    value: float,
    unit: str,
) -> MetricSample:
    sample = session.scalar(
        select(MetricSample)
        .where(
            MetricSample.user_id == user_id,
            MetricSample.metric == metric,
            MetricSample.civil_date == civil_date,
            MetricSample.source_platform == "manual",
        )
        .order_by(MetricSample.observed_at.desc())
        .limit(1)
    )
    if sample is None:
        sample = MetricSample(
            user_id=user_id,
            metric=metric,
            observed_at=observed_at,
            civil_date=civil_date,
            value=value,
            unit=unit,
            source_platform="manual",
        )
    else:
        sample.observed_at = observed_at
        sample.value = value
        sample.unit = unit
    session.add(sample)
    session.flush()
    return sample
