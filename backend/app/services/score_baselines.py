from __future__ import annotations

from dataclasses import dataclass
from datetime import date, timedelta
from itertools import takewhile
from math import exp, isfinite, log
from statistics import mean, median
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from sqlalchemy.orm import Session

from app.core.security import aware
from app.models import DailyBaseline, DailyContext, UserProfile
from app.services.apple_health_mapping import APPLE_HEALTH_PLATFORM
from app.services.health_dates import parse_utc_offset
from app.services.hrv import HRV_METRIC, SDNN
from app.services.score_data import (
    BASELINE_VERSION,
    SKIN_TEMPERATURE,
    STRAIN_LOAD_VERSION,
    ScoreData,
    cached_during_rebuild,
)
from app.services.score_helpers import (
    _circular_mean_minutes,
    _circular_median_minutes,
    _circular_minutes_diff,
    _circular_robust_spread,
    _core_sleep_need_minutes,
    _day_type,
    _days_before,
    _ewma,
    _local_minute,
    _main_sleep,
    _phase_for_count,
    _residual_load_exposure,
    _robust_spread,
    _sleep_efficiency,
    _sleep_source_signature,
)


BASELINE_METHODS = {
    "sleep_minutes": "day_type_main_sleep_median_mad",
    "sleep_start_minute": "day_type_circular_median_mad",
    "sleep_end_minute": "day_type_circular_median_mad",
    "sleep_efficiency": "provider_specific_median_mad",
    HRV_METRIC: "provider_specific_log_{hrv_type}_median_mad",
    "resting_heart_rate": "provider_specific_median_mad",
    SKIN_TEMPERATURE: "provider_relative_median_mad",
    "respiratory_rate": "provider_specific_sleep_window_median_mad",
    "oxygen_saturation": "provider_specific_median_lower_tail",
    "strain_load": "zero_preserving_28_day_half_life_ewma",
    "cardio_residual_exposure": "three_day_cardio_decay_median_mad",
    "muscular_residual_exposure": "three_day_muscular_decay_median_mad",
}
CLOCK_METRICS = {"sleep_start_minute", "sleep_end_minute"}
DAY_TYPE_METRICS = {"sleep_minutes", *CLOCK_METRICS}
SLEEP_METRICS = {"sleep_efficiency", *DAY_TYPE_METRICS}
RESIDUAL_METRICS = {"cardio_residual_exposure", "muscular_residual_exposure"}
EXCLUDED_CONTEXTS = {
    "illness",
    "travel",
    "travel_timezone_shift",
    "sensor_anomaly",
    "device_change",
    "non_wear",
    "overload",
    "overreaching",
}
ALTITUDE_METRICS = {"oxygen_saturation", "respiratory_rate", "resting_heart_rate"}
EWMA_HALF_LIFE_DAYS = 28


@dataclass(frozen=True)
class BaselineObservation:
    day: date
    value: float
    source: str


def rebuild_daily_baselines(
    session: Session,
    *,
    user_id: str,
    profile: UserProfile,
    baseline_date: date,
) -> int:
    session.flush()
    data = ScoreData(session, profile, baseline_date)
    data.load_through(baseline_date)
    count = _upsert_daily_baselines(data, baseline_date)
    data.write_results()
    return count


def _upsert_daily_baselines(data: ScoreData, day: date) -> int:
    for metric in BASELINE_METHODS:
        calculation = _calculate_personal_baseline(data, day, metric)
        baseline = data.baselines.get((day, metric))
        if baseline is None:
            baseline = DailyBaseline(
                user_id=data.user_id,
                baseline_date=day,
                metric=metric,
                algorithm_version=BASELINE_VERSION,
            )
            data.baselines[day, metric] = baseline
        for column, value in calculation.items():
            setattr(baseline, column, value)
        data.session.add(baseline)
    return len(BASELINE_METHODS)


def _calculate_personal_baseline(data: ScoreData, day: date, metric: str) -> dict[str, Any]:
    window_days = 28 if metric in DAY_TYPE_METRICS else 60
    hrv_type = data.hrv_type_on(day) if metric == HRV_METRIC else None
    observations, exclusions = _baseline_observations(data, day, metric, window_days, hrv_type)
    observations, source_metadata = _source_consistent_observations(observations)
    observations = _drop_observation_outliers(observations, metric)
    values = [item.value for item in observations]
    latest_day = observations[-1].day if observations else None
    metadata: dict[str, Any] = {
        "method": BASELINE_METHODS[metric].format(hrv_type=hrv_type),
        "reference_window_days": window_days,
        "recent_trend": _recent_baseline_trend(values, metric),
        "latest_observation_date": latest_day.isoformat() if latest_day else None,
        "days_since_latest_observation": (day - latest_day).days if latest_day else None,
        **source_metadata,
    }
    if metric in DAY_TYPE_METRICS:
        metadata["day_type"] = _day_type(day)
    if metric == "sleep_minutes":
        metadata["adequacy_target_minutes"] = _core_sleep_need_minutes(data.profile, day)
        metadata["naps_included"] = False
    if metric == SKIN_TEMPERATURE:
        metadata["provider_relative_measurement"] = True
        metadata["cycle_aware"] = False
    if metric == "strain_load":
        metadata["weekday"] = day.weekday()
        metadata["weekday_recent_mean"] = _weekday_mean(observations, day.weekday())
    if metric == "strain_load" or metric in RESIDUAL_METRICS:
        metadata["missing_days_are_zero"] = False
        metadata["genuine_rest_days_are_zero"] = True

    statistics = (None,) * 5
    if values:
        statistics = map(float, _baseline_statistics(values, metric, hrv_type, metadata))
    average, centre, spread, lower, upper = statistics
    phase = _phase_for_count(len(observations))
    if phase == "personalized" and not metadata["source_consistent"]:
        phase = "calibrating"
    return {
        "window_days": window_days,
        "valid_day_count": len(observations),
        "confidence_phase": phase,
        "included_dates": [item.day.isoformat() for item in observations],
        "exclusions": exclusions,
        "mean_value": average,
        "median_value": centre,
        "spread_value": spread,
        "lower_bound": lower,
        "upper_bound": upper,
        "metadata_json": metadata,
    }


def _baseline_statistics(
    values: list[float],
    metric: str,
    hrv_type: str | None,
    metadata: dict[str, Any],
) -> tuple[float, float, float, float, float]:
    if metric in CLOCK_METRICS:
        centre = _circular_median_minutes(values)
        spread = _circular_robust_spread(values, centre)
        average = _circular_mean_minutes(values)
        return average, centre, spread, (centre - 2 * spread) % 1440, (centre + 2 * spread) % 1440

    if metric == HRV_METRIC:
        log_values = [log(value) for value in values]
        log_centre = float(median(log_values))
        log_spread = _robust_spread(log_values)
        lower = exp(log_centre - 2 * log_spread)
        upper = exp(log_centre + 2 * log_spread)
        metadata["transform"] = f"natural_log_{hrv_type}"
        metadata["hrv_measurement_type"] = hrv_type
        metadata["log_spread"] = log_spread
        return exp(mean(log_values)), exp(log_centre), (upper - lower) / 4, lower, upper

    average = float(mean(values))
    if metric == SKIN_TEMPERATURE and APPLE_HEALTH_PLATFORM in (metadata["source"] or ""):
        spread = float(median(abs(value) for value in values) * 1.4826)
        metadata["method"] = "apple_wrist_temperature_rolling_median_reference"
        metadata["reference_centre_fixed"] = True
        return average, 0.0, spread, -2 * spread, 2 * spread

    centre = float(median(values))
    spread = _robust_spread(values)
    if metric == "oxygen_saturation":
        metadata["lower_tail_percentile"] = 10
        metadata["one_sided"] = "lower"
        return average, centre, spread, _percentile(values, 0.10), 100.0
    if metric == "strain_load":
        centre = _ewma(values, 1 - exp(log(0.5) / EWMA_HALF_LIFE_DAYS))
        metadata["ewma_half_life_days"] = EWMA_HALF_LIFE_DAYS
        return average, centre, spread, max(0.0, centre - 2 * spread), centre + 2 * spread
    lower = centre - 2 * spread if spread > 0 else centre
    upper = centre + 2 * spread if spread > 0 else centre
    if metric == "sleep_efficiency":
        lower, upper = max(0.0, lower), min(1.0, upper)
    return average, centre, spread, lower, upper


def _baseline_observations(
    data: ScoreData,
    baseline_date: date,
    metric: str,
    window_days: int,
    hrv_type: str | None,
) -> tuple[list[BaselineObservation], list[dict[str, Any]]]:
    exclusions: list[dict[str, Any]] = []
    observations: list[BaselineObservation] = []
    for day in _days_before(baseline_date, window_days):
        if (
            metric in DAY_TYPE_METRICS
            and _day_type(day) != _day_type(baseline_date)
            and _baseline_context_exclusion(data, day, metric) is None
        ):
            continue
        observation, exclusion = _baseline_observation(data, day, metric, hrv_type)
        if observation is not None:
            observations.append(observation)
        else:
            exclusions.append({"date": day.isoformat(), "reason": exclusion})
    return observations, exclusions


@cached_during_rebuild
def _baseline_observation(
    data: ScoreData,
    day: date,
    metric: str,
    hrv_type: str | None,
) -> tuple[BaselineObservation | None, str | None]:
    context_exclusion = _baseline_context_exclusion(data, day, metric)
    if context_exclusion:
        return None, context_exclusion
    value = _metric_value_for_baseline(data, day, metric, hrv_type)
    if value is None or not isfinite(value) or (metric == HRV_METRIC and value <= 0):
        return None, "missing_metric"
    summary = data.summaries.get(day)
    if (
        summary
        and summary.data_quality == "missing"
        and metric != "strain_load"
        and metric not in SLEEP_METRICS
    ):
        return None, "missing_daily_summary"
    source = _metric_source_for_day(data, day, metric, hrv_type)
    return BaselineObservation(day=day, value=value, source=source), None


def _metric_value_for_baseline(
    data: ScoreData,
    day: date,
    metric: str,
    hrv_type: str | None,
) -> float | None:
    if metric == "strain_load":
        score = data.scores.get((day, "strain"))
        return score.value if score else None
    if metric in RESIDUAL_METRICS:
        exposure = _residual_load_exposure(data, day, metric.removesuffix("_residual_exposure"))
        return exposure[0] if exposure is not None else None
    if metric in SLEEP_METRICS:
        sleep = _main_sleep(data, day)
        return _sleep_metric_value(data, sleep, metric) if sleep is not None else None
    if metric == SKIN_TEMPERATURE:
        return _mean_skin_temperature(data, day)
    summary = data.summaries.get(day)
    if metric == HRV_METRIC:
        metric = "hrv_sdnn" if hrv_type == SDNN else "hrv_rmssd"
    value = getattr(summary, metric, None)
    return float(value) if value is not None else None


def _sleep_metric_value(data: ScoreData, sleep: Any, metric: str) -> float | None:
    if metric == "sleep_minutes":
        return float(sleep.minutes_asleep) if sleep.minutes_asleep is not None else None
    if metric == "sleep_efficiency":
        return _sleep_efficiency(sleep)
    moment = sleep.start_time if metric == "sleep_start_minute" else sleep.end_time
    return _local_minute(data.profile, moment)


def _mean_skin_temperature(data: ScoreData, day: date) -> float | None:
    values = data.skin_temperatures.get(day)
    return float(mean(values)) if values else None


def _metric_source_for_day(
    data: ScoreData,
    day: date,
    metric: str,
    hrv_type: str | None = None,
) -> str:
    if metric == "strain_load" or metric in RESIDUAL_METRICS:
        return STRAIN_LOAD_VERSION
    sleep = _main_sleep(data, day)
    if metric in SLEEP_METRICS:
        signature = _sleep_source_signature(data, sleep) if sleep is not None else None
        return ":".join(signature) if signature else "unknown"
    if hrv_type == SDNN and sleep is not None:
        sources = data.sleep_sdnn_sources.get(sleep.id)
    else:
        sources = data.metric_sources.get((metric, hrv_type, day))
    return sources.most_common(1)[0][0] if sources else "unknown"


def _source_consistent_observations(
    observations: list[BaselineObservation],
) -> tuple[list[BaselineObservation], dict[str, Any]]:
    if not observations:
        return [], {"source": None, "source_consistent": False}
    latest_source = observations[-1].source
    comparable = list(takewhile(lambda item: item.source == latest_source, reversed(observations)))
    comparable.reverse()
    return comparable, {
        "source": latest_source,
        "source_consistent": latest_source != "unknown",
        "source_run_start": comparable[0].day.isoformat(),
    }


def _drop_observation_outliers(
    observations: list[BaselineObservation],
    metric: str,
) -> list[BaselineObservation]:
    if len(observations) < 8 or metric == "strain_load":
        return observations
    values = [item.value for item in observations]
    if metric in CLOCK_METRICS:
        centre = _circular_median_minutes(values)
        spread = _circular_robust_spread(values, centre)
        distances = [_circular_minutes_diff(value, centre) for value in values]
    else:
        if metric == HRV_METRIC:
            values = [log(value) for value in values]
        centre = float(median(values))
        spread = _robust_spread(values)
        distances = [abs(value - centre) for value in values]
    if spread == 0:
        return observations
    return [
        item for item, distance in zip(observations, distances) if distance <= 4 * spread
    ]


def _recent_baseline_trend(values: list[float], metric: str) -> dict[str, Any]:
    recent = values[-7:]
    if not recent:
        return {"valid_readings": 0, "value": None}
    if metric in CLOCK_METRICS:
        value = _circular_mean_minutes(recent)
    elif metric == HRV_METRIC:
        value = exp(mean([log(item) for item in recent]))
    else:
        value = mean(recent)
    return {"valid_readings": len(recent), "value": round(float(value), 4)}


def _weekday_mean(observations: list[BaselineObservation], weekday: int) -> float | None:
    values = [item.value for item in observations if item.day.weekday() == weekday]
    return round(float(mean(values)), 4) if values else None


def _percentile(values: list[float], quantile: float) -> float:
    ordered = sorted(values)
    position = (len(ordered) - 1) * quantile
    lower_index = int(position)
    upper_index = min(lower_index + 1, len(ordered) - 1)
    fraction = position - lower_index
    return ordered[lower_index] + fraction * (ordered[upper_index] - ordered[lower_index])


def _detect_timezone_shift_context(data: ScoreData, day: date) -> None:
    sleeps = _main_sleep(data, day), _main_sleep(data, day - timedelta(days=1))
    if None in sleeps:
        return
    current_offset, previous_offset = (_wake_utc_offset(data, sleep) for sleep in sleeps)
    if current_offset is None or previous_offset is None:
        return
    shift_hours = abs((current_offset - previous_offset).total_seconds()) / 3600
    if shift_hours < 2:
        return
    contexts = data.contexts[day]
    if any(
        context.context_type == "travel_timezone_shift" and context.source == "automatic"
        for context in contexts
    ):
        return
    shift = DailyContext(
        user_id=data.user_id,
        context_date=day,
        context_type="travel_timezone_shift",
        source="automatic",
        severity="moderate",
        value={
            "shift_hours": shift_hours,
            "profile_timezone": data.profile.timezone,
        },
    )
    data.session.add(shift)
    contexts.append(shift)


def _wake_utc_offset(data: ScoreData, sleep: Any) -> timedelta | None:
    """The offset where the user woke. The database keeps only the instant, so ask the source record."""
    offset, zone_name = data.sleep_zones.get(sleep.raw_record_id, (None, None))
    zone = parse_utc_offset(offset)
    if zone is None and zone_name:
        try:
            zone = ZoneInfo(zone_name)
        except (ZoneInfoNotFoundError, ValueError, OSError):
            return None
    return aware(sleep.end_time).astimezone(zone).utcoffset() if zone is not None else None


def _baseline_context_exclusion(data: ScoreData, day: date, metric: str) -> str | None:
    for context in data.contexts.get(day, []):
        if context.context_type in EXCLUDED_CONTEXTS:
            return context.context_type
        if context.context_type == "altitude" and metric in ALTITUDE_METRICS:
            return context.context_type
    return None
