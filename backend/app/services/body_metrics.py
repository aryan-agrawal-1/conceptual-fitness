from __future__ import annotations

from dataclasses import dataclass
from datetime import date

from sqlalchemy import or_, select
from sqlalchemy.orm import Session

from app.models import MetricSample, UserProfile


def preferred_body_sample(
    session: Session,
    *,
    user_id: str,
    metric: str,
    preference: str | None,
    end: date | None = None,
) -> MetricSample | None:
    statement = select(MetricSample).where(
        MetricSample.user_id == user_id,
        MetricSample.metric == metric,
    )
    if preference == "manual":
        statement = statement.where(MetricSample.source_platform == "manual")
    elif preference is not None:
        statement = statement.where(
            or_(MetricSample.source_platform.is_(None), MetricSample.source_platform != "manual")
        )
    if end is not None:
        statement = statement.where(MetricSample.civil_date <= end)
    return session.scalar(statement.order_by(MetricSample.observed_at.desc()).limit(1))


@dataclass(frozen=True)
class CurrentBody:
    height_sample: MetricSample | None
    weight_sample: MetricSample | None
    height_cm: float | None
    weight_kg: float | None

    @property
    def bmi(self) -> float | None:
        return body_mass_index(self.height_cm, self.weight_kg)


def current_body(session: Session, profile: UserProfile) -> CurrentBody:
    height, weight = (
        preferred_body_sample(
            session,
            user_id=profile.user_id,
            metric=metric,
            preference=getattr(profile, f"{metric}_source_preference"),
        )
        for metric in ("height", "weight")
    )
    return CurrentBody(
        height_sample=height,
        weight_sample=weight,
        height_cm=height.value * 100 if height is not None else profile.height_cm,
        weight_kg=weight.value if weight is not None else profile.weight_kg,
    )


def body_mass_index(height_cm: float | None, weight_kg: float | None) -> float | None:
    if height_cm is None or weight_kg is None or height_cm <= 0:
        return None
    height_m = height_cm / 100
    return round(weight_kg / (height_m * height_m), 1)
