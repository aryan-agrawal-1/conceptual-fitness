from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
from datetime import date, timedelta
from statistics import mean
from typing import Any

from fastapi import APIRouter, HTTPException, Query

from app.api.deps import CurrentUser, DbSession
from app.api.routes import sleep, workouts
from app.models import DailyBaseline, DailySummary, UserProfile
from app.services.detail_metrics import (
    DailyMetricReads,
    activity_hours_by_metric,
    heart_rate_minutes,
    latest_heart_rate_minutes,
    load_daily_metrics,
)
from app.services.detail_payloads import (
    Period,
    attributes,
    average,
    date_range,
    period_window,
    rounded,
)
from app.services.detail_scores import (
    daily_scores,
    score_values_by_type,
    sleep_sessions as sleep_session_rows,
    sleep_targets_by_date,
)
from app.services.detail_workouts import completed_workouts
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.metric_rollups import (
    ACTIVITY_HOURLY_RETENTION_DAYS,
    HEART_RATE_MINUTE_RETENTION_DAYS,
)


router = APIRouter(tags=["metrics"])


@dataclass(frozen=True)
class MetricDetailConfig:
    metric: str
    unit: str
    summary_field: str | None = None
    uses_intervals: bool = False
    higher_is_better: bool | None = None
    has_baseline: bool = False


METRIC_DETAIL_CONFIGS = {
    config.metric: config
    for config in (
        MetricDetailConfig("steps", "count", "steps", uses_intervals=True, higher_is_better=True),
        MetricDetailConfig("total_calories", "kcal", "total_calories", uses_intervals=True),
        MetricDetailConfig("distance", "meters", "distance_meters", uses_intervals=True),
        MetricDetailConfig("heart_rate", "bpm"),
        MetricDetailConfig("skin_temperature_variation", "celsius", has_baseline=True),
        MetricDetailConfig(
            "resting_heart_rate",
            "bpm",
            "resting_heart_rate",
            higher_is_better=False,
            has_baseline=True,
        ),
        MetricDetailConfig(
            "heart_rate_variability",
            "ms",
            "heart_rate_variability",
            higher_is_better=True,
            has_baseline=True,
        ),
        MetricDetailConfig(
            "oxygen_saturation",
            "percent",
            "oxygen_saturation",
            has_baseline=True,
        ),
        MetricDetailConfig(
            "respiratory_rate",
            "breaths_per_min",
            "respiratory_rate",
            higher_is_better=False,
            has_baseline=True,
        ),
        MetricDetailConfig("vo2_max", "ml_per_kg_min", higher_is_better=True),
    )
}
ACTIVITY_HOUR_METRICS = ("steps", "total_calories", "distance")
SOURCE_FIELDS = ("unit", "source_platform", "source_device")


@router.get("/metrics/{metric}/detail")
def metric_detail(
    session: DbSession,
    user: CurrentUser,
    metric: str,
    selected_date: date | None = Query(default=None, alias="date"),
    timeframe: str = Query(default="week", pattern="^(day|week|month|year)$"),
) -> dict[str, object]:
    config = METRIC_DETAIL_CONFIGS.get(metric)
    if config is None:
        raise HTTPException(status_code=404, detail="Unknown metric")
    profile = get_or_create_profile(session, user.id)
    start, end = period_window(selected_date or local_date_for_profile(profile), timeframe)
    first_day, previous_end = period_window(start - timedelta(days=1), timeframe)
    reads = load_daily_metrics(session, user.id, [(config, first_day, end)])
    points = _daily_metric_points(config, start, end, reads)
    previous_points = _daily_metric_points(config, first_day, previous_end, reads)
    baselines = reads.baselines.get(metric, {})
    series = [_series_point(point, baselines) for point in points]
    comparisons = Counter(point["comparison"] for point in series)

    payload: dict[str, object] = {
        **_latest_reading(points, baselines),
        "summary": _period_summary(points, previous_points, baselines),
        "chart": {
            "kind": _metric_chart_kind(metric, timeframe),
            "points": series,
        },
        "distribution": {
            "within_count": comparisons["normal"],
            "below_count": comparisons["below"],
            "above_count": comparisons["above"],
            "missing_count": len(points) - len(_measured(points)),
        },
        "coverage": {"expected_days": len(points), "valid_days": len(_measured(points))},
        "series": series,
    }
    if metric == "heart_rate":
        payload.update(_heart_rate_detail_extras(session, profile, Period(timeframe, start, end)))
    if metric in ACTIVITY_HOUR_METRICS:
        hours = (
            activity_hours_by_metric(session, user.id, [metric], start).get(metric, [])
            if timeframe == "day"
            else []
        )
        payload["intraday"] = {
            "available": bool(hours),
            "retention_days": ACTIVITY_HOURLY_RETENTION_DAYS,
            "points": _activity_hour_points(hours),
        }
    return payload


router.include_router(sleep.router)
router.include_router(workouts.router)


def dashboard_metric_summaries(
    session: DbSession,
    user_id: str,
    end: date,
    window_days: int,
) -> tuple[DailyMetricReads, dict[str, dict[str, object]]]:
    start = end - timedelta(days=window_days - 1)
    week_start = end - timedelta(days=6)
    configs = METRIC_DETAIL_CONFIGS.values()
    windows = {
        config.metric: (start, end)
        if config.metric == "heart_rate"
        else period_window(end, _dashboard_timeframe(config.metric))
        for config in configs
    }
    reads = load_daily_metrics(
        session,
        user_id,
        [
            (config, min(windows[config.metric][0], week_start), windows[config.metric][1])
            for config in configs
        ],
    )
    summaries = {"sleep": _sleep_card(session, user_id, start, end)}
    for config in configs:
        baselines = reads.baselines.get(config.metric, {})
        points = _daily_metric_points(config, *windows[config.metric], reads)
        if config.metric == "heart_rate":
            points = _heart_rate_points(session, user_id, start, end, reads) or points
        week = _daily_metric_points(config, week_start, end, reads)
        summaries[config.metric] = {
            **_metric_card(config, points, baselines),
            "week_points": [_week_point(_series_point(point, baselines)) for point in week],
        }
    return reads, summaries


def _week_point(point: dict[str, Any]) -> dict[str, object]:
    fields = ("date", "value", "baseline_value", "baseline_lower_bound", "baseline_upper_bound")
    return {field: point.get(field) for field in fields}


def _heart_rate_points(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
    reads: DailyMetricReads,
) -> list[dict[str, Any]]:
    return [
        {
            "date": minute.bucket_start,
            "value": rounded(minute.avg_value),
            "unit": minute.unit,
            "data_quality": _point_quality(
                reads.summaries.get(minute.civil_date), minute.avg_value
            ),
        }
        for minute in latest_heart_rate_minutes(session, user_id, start, end, limit=14)
    ]


def _sleep_card(session: DbSession, user_id: str, start: date, end: date) -> dict[str, object]:
    sleeps = sleep.main_sleeps_by_date(sleep_session_rows(session, user_id, start, end))
    qualities = {
        score.score_date: score.data_quality
        for score in daily_scores(session, user_id, "sleep", start, end, fields=("data_quality",))
    }
    points = [
        {
            "date": day,
            "value": sleeps[day].minutes_asleep,
            "unit": "minutes",
            "data_quality": qualities.get(day, "weak"),
        }
        for day in date_range(start, end)
        if day in sleeps and sleeps[day].minutes_asleep is not None
    ]
    return {
        **_metric_card(MetricDetailConfig("sleep", "minutes", higher_is_better=True), points, {}),
        "week_points": [
            {"date": day, "value": sleeps[day].minutes_asleep if day in sleeps else None}
            for day in date_range(end - timedelta(days=6), end)
        ],
    }


def _dashboard_timeframe(metric: str) -> str:
    if metric in ACTIVITY_HOUR_METRICS:
        return "day"
    return "year" if metric == "vo2_max" else "week"


def _metric_card(
    config: MetricDetailConfig,
    points: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    return {
        "metric": config.metric,
        "unit": config.unit,
        **_latest_reading(points, baselines),
        "higher_is_better": config.higher_is_better,
    }


def _heart_rate_detail_extras(
    session: DbSession,
    profile: UserProfile,
    period: Period,
) -> dict[str, object]:
    start, end = period.start, period.end
    minutes = heart_rate_minutes(session, profile.user_id, start, end) if period.is_day else []
    recent = completed_workouts(session, profile.user_id, start, end, limit=12)
    workout_payloads = workouts.workout_summary_payloads(session, profile, recent)
    return {
        "intraday": {
            "available": bool(minutes),
            "retention_days": HEART_RATE_MINUTE_RETENTION_DAYS,
            "points": [
                {
                    "observed_at": minute.bucket_start,
                    "date": minute.civil_date,
                    "value": rounded(minute.avg_value),
                    **attributes(minute, *SOURCE_FIELDS),
                }
                for minute in minutes
            ],
        },
        "drivers": {
            "sleep": _heart_rate_sleep_driver(session, profile, period),
            "workouts": workout_payloads,
        },
        "zones": {
            "source": "workouts",
            "items": workouts.period_zone_payloads(workout_payloads),
        },
    }


def _activity_hour_points(hours: list[Any]) -> list[dict[str, object]]:
    return [
        {
            "bucket_start": hour.bucket_start,
            "date": hour.civil_date,
            "value": rounded(hour.sum_value),
            **attributes(hour, *SOURCE_FIELDS),
        }
        for hour in hours
    ]


def _heart_rate_sleep_driver(
    session: DbSession,
    profile: UserProfile,
    period: Period,
) -> dict[str, object]:
    user_id = profile.user_id
    start, end = period.start, period.end
    sleeps = sleep.main_sleeps_by_date(sleep_session_rows(session, user_id, start, end))
    day_before = start - timedelta(days=1)
    values = score_values_by_type(session, user_id, ("sleep", "strain"), day_before, end)
    targets = sleep_targets_by_date(session, user_id, profile, values["strain"], start, end)
    stats = sleep.sleep_period_stats(profile, targets, sleeps)
    scores = {day: value for day, value in values["sleep"].items() if day >= start}
    return {
        "sleep_minutes": sleeps[max(sleeps)].minutes_asleep if sleeps else None,
        "average_sleep_minutes": stats["average_sleep_minutes"],
        "sleep_debt_minutes": stats["sleep_debt_minutes"],
        "latest_score": rounded(scores[max(scores)]) if scores else None,
        "average_score": rounded(average([v for v in scores.values() if v is not None])),
    }


def _daily_metric_points(
    config: MetricDetailConfig,
    start: date,
    end: date,
    reads: DailyMetricReads,
) -> list[dict[str, Any]]:
    days = date_range(start, end)
    rollups = reads.rollups.get(config.metric, {})
    sample_values = {
        day: [rollups[day].avg_value]
        for day in days
        if day in rollups and rollups[day].avg_value is not None
    } or reads.samples.get(config.metric, {})
    interval_totals = reads.interval_totals.get(config.metric, {})
    points = []
    for day in days:
        summary = reads.summaries.get(day)
        samples = sample_values.get(day, [])
        value = getattr(summary, config.summary_field) if summary and config.summary_field else None
        if value is None and samples:
            value = samples[0] if len(samples) == 1 else mean(samples)
        if value is None:
            value = interval_totals.get(day)
        point = {
            "date": day,
            "value": rounded(value),
            "unit": config.unit,
            "data_quality": _point_quality(summary, value),
        }
        if config.metric == "heart_rate":
            rollup = rollups.get(day)
            lowest = (rollup and rollup.min_value) or min(samples, default=None)
            highest = (rollup and rollup.max_value) or max(samples, default=None)
            point["min_value"] = rounded(lowest)
            point["max_value"] = rounded(highest)
        points.append(point)
    return points


def _point_quality(summary: DailySummary | None, value: float | None) -> str:
    if value is None:
        return "missing"
    return summary.data_quality if summary is not None else "weak"


def _measured(points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [point for point in points if point["value"] is not None]


def _latest_reading(
    points: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    measured = _measured(points)
    current = measured[-1] if measured else None
    previous = measured[-2] if len(measured) >= 2 else None
    change = current["value"] - previous["value"] if previous else None
    baseline = baselines.get(current["date"]) if current else None
    return {
        "current": _compact_point(current),
        "previous": _compact_point(previous),
        "trend": {"direction": _trend_direction(rounded(change))},
        "baseline": {
            "comparison": _comparison(current["value"], baseline.lower_bound, baseline.upper_bound)
        }
        if baseline
        else None,
        "data_quality": current["data_quality"] if current else "missing",
    }


def _compact_point(point: dict[str, Any] | None) -> dict[str, object] | None:
    return point and {field: point[field] for field in ("date", "value", "unit")}


def _series_point(
    point: dict[str, Any],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    baseline = baselines.get(point["date"]) if point["value"] is not None else None
    if baseline is None:
        return {**point, "baseline_value": None, "comparison": "unknown"}
    lower, upper = baseline.lower_bound, baseline.upper_bound
    return {
        **point,
        "baseline_value": rounded(baseline.median_value),
        "comparison": _comparison(point["value"], lower, upper),
        "baseline_lower_bound": rounded(lower),
        "baseline_upper_bound": rounded(upper),
    }


def _comparison(value: float | None, lower: float | None, upper: float | None) -> str:
    if value is None or lower is None or upper is None:
        return "unknown"
    if value < lower:
        return "below"
    return "above" if value > upper else "normal"


def _trend_direction(change: float | None) -> str:
    if change is None:
        return "unknown"
    if abs(change) < 0.01:
        return "flat"
    return "up" if change > 0 else "down"


def _period_summary(
    points: list[dict[str, Any]],
    previous_points: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    measured = _measured(points)
    latest = measured[-1] if measured else None
    current_average = average([point["value"] for point in measured])
    previous_average = average([point["value"] for point in _measured(previous_points)])
    change = (
        rounded(current_average - previous_average)
        if current_average is not None and previous_average is not None
        else None
    )
    return {
        "primary_value": rounded(current_average),
        "latest_value": latest["value"] if latest else None,
        **_period_baseline(measured, baselines),
        "trend": _trend_direction(change),
        "absolute_change": change,
        "valid_days": len(measured),
        "period_days": len(points),
        "data_quality": latest["data_quality"] if latest else "missing",
    }


def _period_baseline(
    measured: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    compared = [point for point in measured if point["date"] in baselines]
    entries = [baselines[point["date"]] for point in compared]
    value = average([point["value"] for point in compared])
    lower, upper = (
        rounded(average([bound for bound in bounds if bound is not None]))
        for bounds in (
            [entry.lower_bound for entry in entries],
            [entry.upper_bound for entry in entries],
        )
    )
    return {
        "baseline_lower_bound": lower,
        "baseline_upper_bound": upper,
        "baseline_relation": _comparison(value, lower, upper),
        "confidence_phase": entries[-1].confidence_phase if entries else None,
    }


def _metric_chart_kind(metric: str, timeframe: str | None) -> str:
    if metric != "heart_rate_variability":
        return "daily_metric_baseline"
    return "yearly_hrv_baseline" if timeframe == "year" else "daily_hrv_baseline"
