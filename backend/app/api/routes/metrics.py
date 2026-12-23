from __future__ import annotations

from collections import Counter
from collections.abc import Collection
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from itertools import groupby
from statistics import mean
from typing import Any

from fastapi import APIRouter, HTTPException, Query
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.api.routes import sleep, workouts
from app.models import DailyBaseline, DailySummary, MetricInterval, MetricSample, UserProfile
from app.services.detail_metrics import (
    DailyMetricReads,
    activity_hours_by_metric,
    heart_rate_minutes,
    latest_heart_rate_minutes,
    load_daily_metrics,
)
from app.services.detail_payloads import (
    PERIOD_ADJECTIVES,
    Period,
    attributes,
    average,
    date_range,
    period_window,
    rounded,
    value_counts,
)
from app.services.detail_scores import (
    daily_scores,
    score_values_by_type,
    sleep_sessions as sleep_session_rows,
    sleep_targets_by_date,
)
from app.services.detail_workouts import completed_workouts
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    timezone_for_profile,
)
from app.services.metric_rollups import (
    ACTIVITY_HOURLY_RETENTION_DAYS,
    HEART_RATE_MINUTE_RETENTION_DAYS,
    HIGH_VOLUME_METRICS,
    rollup_points_for_metric,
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
    period_title: str | None = None


METRIC_DETAIL_CONFIGS = {
    config.metric: config
    for config in (
        MetricDetailConfig("steps", "count", "steps", uses_intervals=True, higher_is_better=True),
        MetricDetailConfig("active_calories", "kcal", "active_calories", uses_intervals=True),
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
            period_title="Resting HR",
        ),
        MetricDetailConfig(
            "heart_rate_variability",
            "ms",
            "heart_rate_variability",
            higher_is_better=True,
            has_baseline=True,
            period_title="HRV",
        ),
        MetricDetailConfig(
            "oxygen_saturation",
            "percent",
            "oxygen_saturation",
            has_baseline=True,
            period_title="SpO2",
        ),
        MetricDetailConfig(
            "respiratory_rate",
            "breaths_per_min",
            "respiratory_rate",
            higher_is_better=False,
            has_baseline=True,
            period_title="Respiratory Rate",
        ),
        MetricDetailConfig("vo2_max", "ml_per_kg_min", higher_is_better=True),
    )
}
ACTIVITY_HOUR_METRICS = ("steps", "total_calories", "distance")
DEFAULT_DASHBOARD_METRICS = (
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
)
PREVIEW_FIELDS = (
    "date",
    "value",
    "unit",
    "data_quality",
    "baseline_value",
    "baseline_lower_bound",
    "baseline_upper_bound",
    "comparison",
)
OPTIONAL_PREVIEW_FIELDS = ("bucket_start", "observed_at", "min_value", "max_value")
SOURCE_FIELDS = ("unit", "source_platform", "source_device")


@router.get("/metrics/{metric}/detail")
def metric_detail(
    session: DbSession,
    user: CurrentUser,
    metric: str,
    start: date | None = Query(default=None),
    end: date | None = Query(default=None),
    selected_date: date | None = Query(default=None, alias="date"),
    timeframe: str | None = Query(default=None, pattern="^(day|week|month|year)$"),
) -> dict[str, object]:
    config = METRIC_DETAIL_CONFIGS.get(metric)
    if config is None:
        raise HTTPException(status_code=404, detail="Unknown metric")
    profile = None
    if selected_date is not None or timeframe is not None or start is None or end is None:
        profile = get_or_create_profile(session, user.id)
        timeframe = timeframe or "week"
        start, end = period_window(selected_date or local_date_for_profile(profile), timeframe)

    if end < start:
        raise HTTPException(status_code=422, detail="end must be on or after start")

    first_day = start
    if timeframe:
        first_day, previous_end = period_window(start - timedelta(days=1), timeframe)
    reads = load_daily_metrics(session, user.id, [(config, first_day, end)])
    points = _daily_metric_points(config, start, end, reads)
    previous_points = (
        _daily_metric_points(config, first_day, previous_end, reads) if timeframe else []
    )
    baselines = reads.baselines.get(metric, {})
    series = [_series_point(point, baselines) for point in points]

    payload: dict[str, object] = {
        "metric": metric,
        "unit": config.unit,
        "timeframe": timeframe,
        "range": {"start": start, "end": end},
        **_latest_reading(points, baselines),
        "higher_is_better": config.higher_is_better,
        "summary": _period_summary(config, timeframe, points, previous_points, baselines),
        "chart": {
            "kind": _metric_chart_kind(metric, timeframe),
            "points": series,
        },
        "distribution": _baseline_distribution(series),
        "coverage": _metric_coverage(points),
        "series": series,
    }
    if metric == "heart_rate":
        profile = profile or get_or_create_profile(session, user.id)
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
            "bucket": "hour",
            "points": _activity_hour_points(hours),
        }
    return payload


@router.get("/metrics/dashboard-summary")
def metrics_dashboard_summary(
    session: DbSession,
    user: CurrentUser,
    metrics: str | None = Query(
        default=None,
        description="Comma-separated metric keys. Defaults to the dashboard card metrics.",
    ),
    date: date | None = Query(default=None),
    window_days: int = Query(default=30, ge=1, le=365),
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    end = date or datetime.now(timezone_for_profile(profile)).date()
    names = [name.strip() for name in (metrics or "").split(",") if name.strip()]
    _, summaries = dashboard_metric_summaries(
        session, user.id, names or DEFAULT_DASHBOARD_METRICS, end, window_days
    )
    return {
        "user_id": user.id,
        "date": end,
        "window_days": window_days,
        "metrics": summaries,
    }


@router.get("/metrics/{metric}")
def metric_series(
    session: DbSession,
    user: CurrentUser,
    metric: str,
    start: date = Query(...),
    end: date = Query(...),
) -> dict[str, object]:
    def rows(model: Any, order: Any) -> list[Any]:
        return session.scalars(
            select(model)
            .where(
                model.user_id == user.id,
                model.metric == metric,
                model.civil_date >= start,
                model.civil_date <= end,
            )
            .order_by(order)
        ).all()

    samples = (
        rollup_points_for_metric(session, user_id=user.id, metric=metric, start=start, end=end)
        if metric in HIGH_VOLUME_METRICS
        else []
    )
    intervals = []
    if not samples:
        samples = rows(MetricSample, MetricSample.observed_at)
        intervals = rows(MetricInterval, MetricInterval.start_time)
    return {
        "metric": metric,
        "samples": [
            {
                "observed_at": point.observed_at,
                "date": point.civil_date,
                **attributes(point, "value", *SOURCE_FIELDS),
            }
            for point in samples
        ],
        "intervals": [
            {
                "start_time": interval.start_time,
                "end_time": interval.end_time,
                "date": interval.civil_date,
                **attributes(interval, "value", *SOURCE_FIELDS),
            }
            for interval in intervals
        ],
    }


router.include_router(sleep.router)
router.include_router(workouts.router)


def dashboard_metric_summaries(
    session: DbSession,
    user_id: str,
    metric_names: Collection[str],
    end: date,
    window_days: int,
    *,
    matches_detail: bool = False,
) -> tuple[DailyMetricReads, dict[str, dict[str, object]]]:
    start = end - timedelta(days=window_days - 1)
    week_start = end - timedelta(days=6)
    windows = {}
    for name in metric_names:
        if name == "sleep":
            continue
        if name not in METRIC_DETAIL_CONFIGS:
            raise HTTPException(status_code=404, detail=f"Unknown metric: {name}")
        windows[name] = (
            period_window(end, _dashboard_timeframe(name))
            if matches_detail and name != "heart_rate"
            else (start, end)
        )
    reads = load_daily_metrics(
        session,
        user_id,
        [
            (
                METRIC_DETAIL_CONFIGS[name],
                min(window_start, week_start) if matches_detail else window_start,
                window_end,
            )
            for name, (window_start, window_end) in windows.items()
        ],
    )
    activity_hours = (
        activity_hours_by_metric(
            session, user_id, [name for name in ACTIVITY_HOUR_METRICS if name in windows], end
        )
        if matches_detail
        else {}
    )
    summaries = {}
    for name in metric_names:
        if name == "sleep":
            summaries[name] = _sleep_card(session, user_id, start, end, matches_detail)
            continue
        config = METRIC_DETAIL_CONFIGS[name]
        baselines = reads.baselines.get(name, {})
        if name == "heart_rate":
            summaries[name] = _heart_rate_card(session, user_id, start, end, reads, matches_detail)
        else:
            points = _daily_metric_points(config, *windows[name], reads)
            previews = [_series_point(point, baselines) for point in points]
            if matches_detail and name in ACTIVITY_HOUR_METRICS:
                previews = _activity_hour_points(activity_hours.get(name, []))[-24:]
            elif matches_detail and name == "vo2_max":
                previews = [point for point in previews if point["date"] <= end][-12:]
            else:
                previews = previews[-14:]
            summaries[name] = _metric_card(config, points, baselines, previews)
        if matches_detail:
            week = _daily_metric_points(config, week_start, end, reads)
            summaries[name]["week_points"] = _preview_points(
                [_series_point(point, baselines) for point in week]
            )
    return reads, summaries


def _dashboard_timeframe(metric: str) -> str:
    if metric in ACTIVITY_HOUR_METRICS:
        return "day"
    return "year" if metric == "vo2_max" else "week"


def _metric_card(
    config: MetricDetailConfig,
    points: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
    previews: list[dict[str, Any]],
) -> dict[str, object]:
    return {
        "metric": config.metric,
        "unit": config.unit,
        **_latest_reading(points, baselines),
        "higher_is_better": config.higher_is_better,
        "preview_points": _preview_points(previews),
    }


def _heart_rate_card(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
    reads: DailyMetricReads,
    matches_detail: bool,
) -> dict[str, object]:
    config = METRIC_DETAIL_CONFIGS["heart_rate"]
    minutes = latest_heart_rate_minutes(session, user_id, start, end, limit=24)
    readings = [
        (minute.bucket_start, minute.civil_date, minute.avg_value, minute.unit)
        for minute in minutes[-14:]
    ] or [
        (sample.observed_at, sample.civil_date, sample.value, sample.unit)
        for sample in _latest_heart_rate_samples(session, user_id, start, end)
    ]
    points = [
        {
            "date": observed_at,
            "value": rounded(value),
            "unit": unit,
            "data_quality": _point_quality(reads.summaries.get(day), value),
        }
        for observed_at, day, value, unit in readings
    ] or _daily_metric_points(config, start, end, reads)
    previews = points[-14:]
    if matches_detail:
        if any(minute.civil_date != end for minute in minutes):
            minutes = latest_heart_rate_minutes(session, user_id, end, end, limit=24)
        previews = [
            {
                "observed_at": minute.bucket_start,
                "date": minute.civil_date,
                "value": rounded(minute.avg_value),
                "unit": minute.unit,
            }
            for minute in minutes
        ] or previews
    return _metric_card(config, points, {}, previews)


def _latest_heart_rate_samples(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
) -> list[MetricSample]:
    return session.scalars(
        select(MetricSample)
        .where(
            MetricSample.user_id == user_id,
            MetricSample.metric == "heart_rate",
            MetricSample.civil_date >= start,
            MetricSample.civil_date <= end,
        )
        .order_by(MetricSample.observed_at.desc())
        .limit(14)
    ).all()[::-1]


def _sleep_card(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
    matches_detail: bool,
) -> dict[str, object]:
    week_start = end - timedelta(days=6)
    sleeps = sleep.main_sleeps_by_date(
        sleep_session_rows(
            session,
            user_id,
            min(start, week_start) if matches_detail else start,
            end,
            stages_from=end if matches_detail else None,
        )
    )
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
    config = MetricDetailConfig("sleep", "minutes", higher_is_better=True)
    card = _metric_card(config, points, {}, points[-14:])
    if matches_detail:
        stages = sleep.sleep_stages_summary(sleeps[end]) if end in sleeps else []
        card["preview_points"] = [
            {"stage": stage["type"], "duration_minutes": stage["minutes"]} for stage in stages[-8:]
        ]
        card["week_points"] = [
            {
                "date": day,
                "value": sleeps[day].minutes_asleep if day in sleeps else None,
                "unit": "minutes",
            }
            for day in date_range(week_start, end)
        ]
    return card


def _preview_points(points: list[dict[str, Any]]) -> list[dict[str, object]]:
    return [
        {
            **{field: point.get(field) for field in PREVIEW_FIELDS},
            **{
                field: point[field]
                for field in OPTIONAL_PREVIEW_FIELDS
                if point.get(field) is not None
            },
        }
        for point in points
    ]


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
        "target_sleep_minutes": stats["target_sleep_minutes"],
        "sleep_debt_minutes": stats["sleep_debt_minutes"],
        "target_met_nights": stats["target_met_nights"],
        "short_sleep_nights": stats["slept_nights"] - stats["target_met_nights"],
        "slept_nights": stats["slept_nights"],
        "period_days": period.day_count,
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
            point["sample_count"] = rollup.sample_count if rollup else len(samples)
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
    return {
        "current": _compact_point(current),
        "previous": _compact_point(previous),
        "trend": {
            "direction": _trend_direction(rounded(change)),
            "absolute_change": rounded(change),
            "percent_change": rounded(change / abs(previous["value"]) * 100)
            if previous and previous["value"]
            else None,
            "window_average": rounded(average([point["value"] for point in measured])),
        },
        "baseline": _baseline_payload(current, baselines) if current else None,
        "data_quality": current["data_quality"] if current else "missing",
    }


def _compact_point(point: dict[str, Any] | None) -> dict[str, object] | None:
    return point and {field: point[field] for field in ("date", "value", "unit")}


def _baseline_payload(
    point: dict[str, Any],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object] | None:
    baseline = baselines.get(point["date"])
    if baseline is None:
        return None
    median, lower, upper = baseline.median_value, baseline.lower_bound, baseline.upper_bound
    return {
        "value": rounded(median),
        "lower_bound": rounded(lower),
        "upper_bound": rounded(upper),
        "comparison": _comparison(point["value"], lower, upper),
        "delta": rounded(point["value"] - median) if median is not None else None,
        "confidence_phase": baseline.confidence_phase,
    }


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
    config: MetricDetailConfig,
    timeframe: str | None,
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
        "title": _metric_title(config, timeframe),
        "primary_value": rounded(current_average),
        "latest_value": latest["value"] if latest else None,
        "previous_period_value": rounded(previous_average),
        **_period_baseline(measured, baselines),
        "trend": _trend_direction(change),
        "absolute_change": change,
        "valid_days": len(measured),
        "missing_days": len(points) - len(measured),
        "period_days": len(points),
        "data_quality": latest["data_quality"] if latest else "missing",
    }


def _metric_title(config: MetricDetailConfig, timeframe: str | None) -> str:
    if config.period_title is None:
        return config.metric.replace("_", " ").title()
    if timeframe is None:
        return config.period_title
    return f"{PERIOD_ADJECTIVES[timeframe]} {config.period_title}"


def _period_baseline(
    measured: list[dict[str, Any]],
    baselines: dict[date, DailyBaseline],
) -> dict[str, object]:
    compared = [point for point in measured if point["date"] in baselines]
    entries = [baselines[point["date"]] for point in compared]
    value = average([point["value"] for point in compared])
    median, lower, upper = (
        rounded(average([bound for bound in bounds if bound is not None]))
        for bounds in (
            [entry.median_value for entry in entries],
            [entry.lower_bound for entry in entries],
            [entry.upper_bound for entry in entries],
        )
    )
    return {
        "baseline_value": median,
        "baseline_lower_bound": lower,
        "baseline_upper_bound": upper,
        "baseline_relation": _comparison(value, lower, upper),
        "baseline_delta": rounded(value - median) if median is not None else None,
        "confidence_phase": entries[-1].confidence_phase if entries else None,
    }


def _metric_chart_kind(metric: str, timeframe: str | None) -> str:
    if metric != "heart_rate_variability":
        return "daily_metric_baseline"
    return "yearly_hrv_baseline" if timeframe == "year" else "daily_hrv_baseline"


def _baseline_distribution(series: list[dict[str, Any]]) -> dict[str, object]:
    comparisons = [point["comparison"] for point in series]
    counts = Counter(comparisons)
    streaks = [
        len(list(streak)) for comparison, streak in groupby(comparisons) if comparison == "below"
    ]
    return {
        "within_count": counts["normal"],
        "below_count": counts["below"],
        "above_count": counts["above"],
        "missing_count": len(series) - len(_measured(series)),
        "unknown_count": counts["unknown"],
        "longest_below_streak": max(streaks, default=0),
    }


def _metric_coverage(points: list[dict[str, Any]]) -> dict[str, object]:
    valid_days = len(_measured(points))
    return {
        "expected_days": len(points),
        "valid_days": valid_days,
        "completeness": round(valid_days / len(points), 3),
        "quality_counts": value_counts(point["data_quality"] for point in points),
    }
