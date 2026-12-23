from __future__ import annotations

from datetime import UTC, date, datetime, timedelta
from math import atan2, cos, pi, sin
from statistics import mean, median
from typing import Any

from app.core.security import utcnow
from app.models import DailyScore, ScoreStatus, SleepSession, UserProfile
from app.services.health_dates import age_on, timezone_for_profile
from app.services.score_data import (
    BASELINE_VERSION as BASELINE_VERSION,
    READINESS_SCORE_VERSION as READINESS_SCORE_VERSION,
    SCORE_VERSIONS,
    STRAIN_LOAD_VERSION as STRAIN_LOAD_VERSION,
    ScoreData,
    cached_during_rebuild,
)


RELIABLE_CONFIDENCE = {"moderate", "strong"}
RESIDUAL_LOAD_WEIGHTS = {
    "cardio": (0.60, 0.30, 0.10),
    "muscular": (0.50, 0.30, 0.20),
}


def _save_score(
    data: ScoreData,
    day: date,
    score_type: str,
    *,
    status: ScoreStatus,
    reasons: list[dict[str, Any]],
    value: float | None = None,
    confidence_phase: str = "missing",
    data_quality: str = "missing",
    components: dict[str, Any] | None = None,
    inputs: dict[str, Any] | None = None,
) -> DailyScore:
    score = data.scores.get((day, score_type))
    if score is None:
        score = DailyScore(
            user_id=data.user_id,
            score_date=day,
            score_type=score_type,
            algorithm_version=SCORE_VERSIONS[score_type],
        )
        data.session.add(score)
        data.scores[day, score_type] = score
    score.value = None if value is None else round(float(value), 1)
    score.value_unit = "load_points" if score_type == "strain" else "score_0_100"
    score.status = status
    score.confidence_phase = confidence_phase
    score.data_quality = data_quality
    score.components = components or {}
    score.inputs = inputs or {}
    score.reasons = reasons
    score.computed_at = utcnow()
    return score


def _reason(
    code: str,
    severity: str,
    message: str,
    direction: str = "negative",
) -> dict[str, str]:
    return {
        "code": code,
        "severity": severity,
        "message": message,
        "direction": direction,
    }


def _cap(reason: str, value: float) -> dict[str, Any]:
    return {"reason": reason, "value": value}


def _apply_caps(value: float, caps: list[dict[str, Any]]) -> tuple[float, list[dict[str, Any]]]:
    exceeded = [cap for cap in caps if value > cap["value"]]
    return min([value, *(cap["value"] for cap in caps)]), exceeded


def _elapsed_minutes(sleep: SleepSession) -> int:
    return int((sleep.end_time - sleep.start_time).total_seconds() / 60)


def _sleep_period_minutes(sleep: SleepSession) -> int:
    return sleep.minutes_in_sleep_period or _elapsed_minutes(sleep)


@cached_during_rebuild
def _main_sleep(data: ScoreData, day: date) -> SleepSession | None:
    return _longest_main_sleep(data.sleeps.get(day, []))


def _longest_main_sleep(sleeps: list[SleepSession]) -> SleepSession | None:
    mains = [sleep for sleep in sleeps if sleep.is_main_sleep]
    return max(
        mains or sleeps,
        key=lambda sleep: sleep.minutes_asleep or _elapsed_minutes(sleep),
        default=None,
    )


def _sleep_source_signature(data: ScoreData, sleep: SleepSession) -> tuple[str, str] | None:
    record = data.record_sources.get(sleep.raw_record_id)
    if record is None:
        return None
    connection_id, platform, device = record
    return connection_id, ":".join(filter(None, (platform, device))) or "google_health"


def _sleep_efficiency(sleep: SleepSession) -> float | None:
    period = _sleep_period_minutes(sleep)
    if sleep.minutes_asleep is None or period <= 0:
        return None
    return sleep.minutes_asleep / period


def _core_sleep_need_minutes(profile: UserProfile, day: date) -> int:
    age = age_on(profile, day)
    if age is not None and age <= 17:
        default, low, high = 540, 480, 600
    elif age is not None and age >= 65:
        default, low, high = 450, 420, 480
    else:
        default, low, high = 480, 420, 540
    return _clamp(profile.sleep_target_minutes or default, low, high)


def _strain_loads(data: ScoreData, days: list[date]) -> list[tuple[date, float]]:
    return [
        (day, float(score.value))
        for day in days
        if (score := data.scores.get((day, "strain"))) is not None and score.value is not None
    ]


def _strain_channel_load(data: ScoreData, day: date, channel: str) -> float | None:
    score = data.scores.get((day, "strain"))
    if score is None or score.value is None or score.status not in {
        ScoreStatus.scored,
        ScoreStatus.in_progress,
    }:
        return None
    load = (score.components or {}).get(f"{channel}_load")
    if not isinstance(load, dict):
        return None
    points = load.get("load_points")
    confidence = load.get("confidence")
    if channel == "muscular" and float(points or 0) <= 0:
        confidence = score.data_quality
    if confidence not in RELIABLE_CONFIDENCE or not isinstance(points, (int, float)):
        return None
    return float(points)


@cached_during_rebuild
def _residual_load_exposure(
    data: ScoreData,
    day: date,
    channel: str,
) -> tuple[float, list[float]] | None:
    loads = [
        _strain_channel_load(data, day - timedelta(days=offset), channel) for offset in range(1, 4)
    ]
    if None in loads:
        return None
    weights = RESIDUAL_LOAD_WEIGHTS[channel]
    return sum(weight * load for weight, load in zip(weights, loads)), loads


def _phase_for_count(count: int) -> str:
    if count <= 0:
        return "missing"
    if count < 7:
        return "provisional"
    if count < 28:
        return "calibrating"
    return "personalized"


def _date_range(start: date, end: date) -> list[date]:
    return [start + timedelta(days=offset) for offset in range((end - start).days + 1)]


def _days_before(day: date, count: int) -> list[date]:
    return _date_range(day - timedelta(days=count), day - timedelta(days=1))


def _day_type(day: date) -> str:
    return "free_day" if day.weekday() >= 5 else "workday"


def _local_minute(profile: UserProfile, value: datetime) -> int:
    if value.tzinfo is not None:
        value = value.astimezone(timezone_for_profile(profile))
    return value.hour * 60 + value.minute


def _comparable_datetime(value: datetime) -> datetime:
    if value.tzinfo is not None:
        return value.astimezone(UTC).replace(tzinfo=None)
    return value


def _clamp(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))


def _robust_spread(values: list[float]) -> float:
    if len(values) <= 1:
        return 0.0
    centre = median(values)
    return float(median([abs(value - centre) for value in values]) * 1.4826)


def _ewma(values: list[float], alpha: float) -> float:
    result = values[0]
    for value in values[1:]:
        result = alpha * value + (1 - alpha) * result
    return result


def _circular_minutes_diff(a: float, b: float) -> float:
    diff = abs(a - b) % 1440
    return min(diff, 1440 - diff)


def _circular_mean_minutes(values: list[float]) -> float:
    angles = [value / 1440 * 2 * pi for value in values]
    angle = atan2(mean([sin(item) for item in angles]), mean([cos(item) for item in angles]))
    return (angle % (2 * pi)) / (2 * pi) * 1440


def _circular_median_minutes(values: list[float]) -> float:
    return min(
        values,
        key=lambda candidate: sum(_circular_minutes_diff(candidate, item) for item in values),
    )


def _circular_robust_spread(values: list[float], centre: float) -> float:
    return float(median([_circular_minutes_diff(value, centre) for value in values]) * 1.4826)


def _interpolate_anchors(value: float, anchors: list[tuple[float, float]]) -> float:
    if value <= anchors[0][0]:
        return float(anchors[0][1])
    for (x0, y0), (x1, y1) in zip(anchors, anchors[1:]):
        if value <= x1:
            ratio = (value - x0) / (x1 - x0)
            return float(y0 + ratio * (y1 - y0))
    return float(anchors[-1][1])
