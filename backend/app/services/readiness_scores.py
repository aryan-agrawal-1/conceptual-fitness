from __future__ import annotations

from datetime import date, timedelta
from math import log
from statistics import median
from typing import Any

from app.models import DailyScore, ScoreStatus, SleepSession
from app.services.hrv import HRV_METRIC
from app.services.health_dates import date_range
from app.services.score_data import SKIN_TEMPERATURE, ScoreData, cached_during_rebuild
from app.services.score_baselines import _mean_skin_temperature
from app.services.score_helpers import (
    RESIDUAL_LOAD_WEIGHTS,
    _apply_caps,
    _cap,
    _clamp,
    _core_sleep_need_minutes,
    _days_before,
    _interpolate_anchors,
    _reason,
    _residual_load_exposure,
    _robust_spread,
    _save_score,
)
from app.services.sleep_scores import (
    _continuity_score,
    _duration_score,
    _scorable_main_sleep,
    _valid_sleep_achieved_minutes,
)


READINESS_V3_CONFIG = {
    "base_weights": {
        "sleep_adequacy_debt": 0.55,
        "autonomic_recovery": 0.45,
    },
    "sleep_weights": {"duration": 0.60, "continuity": 0.25, "burden": 0.15},
    "autonomic_weights": {"hrv": 0.60, "rhr": 0.40},
    "current_autonomic_weight": 0.70,
    "recent_autonomic_weight": 0.30,
    "affected_load_weight": 0.70,
    "better_load_weight": 0.30,
    "load_penalty_weight": 0.40,
    "load_neutral_score": 90.0,
    "duration_ceiling_buffer": 15.0,
}

AUTONOMIC_SCORE_ANCHORS = [
    (-4.0, 0.0),
    (-3.0, 10.0),
    (-2.0, 35.0),
    (-1.5, 50.0),
    (-1.0, 65.0),
    (-0.5, 75.0),
    (0.0, 82.0),
    (0.5, 90.0),
    (1.0, 96.0),
    (1.5, 100.0),
]

LOAD_SCORE_ANCHORS = [
    (0.0, 90.0),
    (0.25, 90.0),
    (0.5, 85.0),
    (1.0, 75.0),
    (2.0, 55.0),
    (3.0, 30.0),
    (4.0, 10.0),
]

BURDEN_SCORE_ANCHORS = [
    (0.0, 95.0),
    (0.25, 90.0),
    (0.5, 82.0),
    (1.0, 68.0),
    (2.0, 42.0),
    (3.0, 20.0),
    (4.0, 0.0),
]

REQUIRED_BLOCKS = ("sleep_adequacy_debt", "autonomic_recovery", "recent_load_fit")

ANOMALY_PENALTIES = (0.0, 5.0, 12.0)
IMPAIRED_ANOMALY_EFFECTS = (
    (0.0, None, None),
    (10.0, 75.0, "persistent_anomaly_with_impaired_autonomic_recovery"),
    (18.0, 60.0, "multiple_persistent_anomalies_with_impaired_autonomic_recovery"),
)
ILLNESS_CAP_MESSAGES = {
    "explicit_illness": "You logged feeling ill, so readiness is limited to 40.",
    "illness_logged_yesterday": (
        "You logged feeling ill yesterday, so readiness is limited to 40 until you log how you feel today."
    ),
}
RESPIRATORY_SIGNALS = (
    ("respiratory_rate", "high", "respiratory_rate_elevated"),
    ("oxygen_saturation", "low", "oxygen_saturation_low"),
)
TEMPERATURE_SIGNALS = ((SKIN_TEMPERATURE, "high", "skin_temperature_elevated"),)


def _upsert_readiness_score(data: ScoreData, day: date) -> DailyScore:
    sleep = _scorable_main_sleep(data, day)
    if sleep is None:
        return _save_score(
            data,
            day,
            "readiness",
            status=ScoreStatus.waiting_for_sleep,
            reasons=[
                _reason(
                    "waiting_for_main_sleep",
                    "info",
                    "Readiness is waiting for the sleep session that ended on this day.",
                )
            ],
        )

    sleep_component = _readiness_sleep_component(data, day, sleep)
    autonomic = _autonomic_component(data, day)
    load_recovery = _load_recovery_component(data, day)
    anomaly = _anomaly_component(data, day, autonomic)
    components = {
        "sleep_adequacy_debt": sleep_component,
        "autonomic_recovery": autonomic,
        "recent_load_fit": load_recovery,
        "illness_anomaly_context": anomaly,
    }
    missing_blocks = [
        key
        for key in REQUIRED_BLOCKS
        if components[key] is None or components[key]["score"] is None
    ]
    confidence = _readiness_confidence(components, score_available=not missing_blocks)
    components["confidence"] = confidence
    inputs = {"main_sleep_id": sleep.id, "uses_same_day_strain": False}
    if missing_blocks:
        return _save_score(
            data,
            day,
            "readiness",
            status=ScoreStatus.missing_data,
            confidence_phase=confidence["phase"],
            data_quality=confidence["data_quality"],
            components=components,
            inputs={
                **inputs,
                "required_blocks_missing": missing_blocks,
                "algorithm_config": READINESS_V3_CONFIG,
            },
            reasons=[
                _reason(
                    "readiness_calibrating",
                    "info",
                    "Readiness needs sleep, an autonomic reference, and three days of reliable load history.",
                    "neutral",
                )
            ],
        )

    base_readiness = sum(
        components[key]["score"] * weight
        for key, weight in READINESS_V3_CONFIG["base_weights"].items()
    )
    load_penalty = READINESS_V3_CONFIG["load_penalty_weight"] * max(
        0.0,
        READINESS_V3_CONFIG["load_neutral_score"] - load_recovery["score"],
    )
    value = _clamp(base_readiness - load_penalty - anomaly["penalty"], 0, 100)
    cap_rules = [*sleep_component["readiness_caps"]]
    duration_ceiling = sleep_component["duration_ceiling"]
    if value > duration_ceiling:
        cap_rules.append(_cap("sleep_duration_ceiling", duration_ceiling))
    if anomaly["readiness_cap"] is not None:
        cap_rules.append(_cap(anomaly["cap_reason"], anomaly["readiness_cap"]))
    value, caps = _apply_caps(value, cap_rules)
    return _save_score(
        data,
        day,
        "readiness",
        value=round(value),
        status=ScoreStatus.scored,
        confidence_phase=confidence["phase"],
        data_quality=confidence["data_quality"],
        components=components,
        inputs={
            **inputs,
            "base_readiness": round(base_readiness, 2),
            "load_penalty": round(load_penalty, 2),
            "anomaly_penalty": anomaly["penalty"],
            "caps_applied": caps,
            "algorithm_config": READINESS_V3_CONFIG,
        },
        reasons=_readiness_reasons(components, caps),
    )


def _readiness_sleep_component(data: ScoreData, day: date, sleep: SleepSession) -> dict[str, Any]:
    weights = READINESS_V3_CONFIG["sleep_weights"]
    core_need = _core_sleep_need_minutes(data.profile, day)
    duration = _duration_score(_valid_sleep_achieved_minutes(data, day, sleep), core_need)
    continuity = _continuity_score(sleep)
    current_burden, previous_burden, missing_nights = _sleep_burden_state(data, day)
    burden_score = _interpolate_anchors(previous_burden / core_need, BURDEN_SCORE_ANCHORS)
    score = None
    if missing_nights < 2:
        numerator = weights["duration"] * duration["score"] + weights["burden"] * burden_score
        denominator = weights["duration"] + weights["burden"]
        if continuity is not None:
            numerator += weights["continuity"] * continuity["score"]
            denominator += weights["continuity"]
        score = round(numerator / denominator, 1)

    fragmented = continuity is not None and continuity["severe_fragmentation"]
    ceiling_buffer = READINESS_V3_CONFIG["duration_ceiling_buffer"]
    duration_ceiling = min(100.0, duration["score"] + ceiling_buffer)
    return {
        "score": score,
        "duration": duration,
        "continuity": continuity,
        "burden_score": round(burden_score, 1),
        "sleep_burden_minutes": round(current_burden, 1),
        "burden_before_latest_shortfall_minutes": round(previous_burden, 1),
        "burden_nights": round(previous_burden / core_need, 3),
        "missing_sleep_nights_7d": missing_nights,
        "duration_ceiling": round(duration_ceiling, 1),
        "readiness_caps": [_cap("severe_fragmentation", 65.0)] if fragmented else [],
    }


def _sleep_burden_state(data: ScoreData, day: date) -> tuple[float, float, int]:
    first_day, burden, latest_shortfall = data.sleep_burden or (data.first_sleep_day, 0.0, 0.0)
    for current in date_range(first_day, day):
        sleep = _scorable_main_sleep(data, current)
        if sleep is None:
            continue
        need = _core_sleep_need_minutes(data.profile, current)
        achieved = _valid_sleep_achieved_minutes(data, current, sleep)
        latest_shortfall = max(0.0, need - achieved - 30)
        extra_sleep = min(120.0, max(0.0, achieved - need))
        burden = max(0.0, 0.90 * burden + latest_shortfall - 0.50 * extra_sleep)
    data.sleep_burden = (day + timedelta(days=1), burden, latest_shortfall)

    recent_nights = date_range(day - timedelta(days=6), day)
    missing_nights = sum(_scorable_main_sleep(data, night) is None for night in recent_nights)
    return burden, max(0.0, burden - latest_shortfall), missing_nights


def _autonomic_component(data: ScoreData, day: date) -> dict[str, Any] | None:
    hrv = _autonomic_metric_component(data, day, HRV_METRIC)
    rhr = _autonomic_metric_component(data, day, "resting_heart_rate")
    available = [component for component in (hrv, rhr) if component is not None]
    if not available:
        return None
    if len(available) == 2:
        weights = READINESS_V3_CONFIG["autonomic_weights"]
        score = weights["hrv"] * hrv["score"] + weights["rhr"] * rhr["score"]
    else:
        score = available[0]["score"]
    return {
        "score": round(score, 1),
        "hrv": hrv,
        "rhr": rhr,
        "available_metrics": len(available),
    }


def _autonomic_metric_component(
    data: ScoreData,
    day: date,
    metric: str,
) -> dict[str, Any] | None:
    current = _metric_z_for_day(data, day, metric)
    if current is None:
        return None
    recent = [
        item["z"]
        for recent_day in _days_before(day, 4)
        if (item := _metric_z_for_day(data, recent_day, metric)) is not None
        and item["measurement_type"] == current["measurement_type"]
    ][-3:]
    recent_z = float(median(recent)) if recent else current["z"]
    combined_z = (
        READINESS_V3_CONFIG["current_autonomic_weight"] * current["z"]
        + READINESS_V3_CONFIG["recent_autonomic_weight"] * recent_z
    )
    favourable = combined_z if metric == HRV_METRIC else -combined_z
    return {
        "score": round(_interpolate_anchors(favourable, AUTONOMIC_SCORE_ANCHORS), 1),
        "value": current["value"],
        "baseline": current["baseline"],
        "spread": current["spread"],
        "current_z": round(current["z"], 3),
        "recent_z": round(recent_z, 3),
        "favourable_deviation": round(favourable, 3),
        "adverse_deviation": round(max(0.0, -favourable), 3),
        "recent_valid_nights": len(recent),
        "reference_days": current["reference_days"],
        "measurement_type": current["measurement_type"],
    }


def _established_baseline(data: ScoreData, day: date, metric: str) -> Any | None:
    baseline = data.baselines.get((day, metric))
    if baseline is None or baseline.median_value is None or baseline.valid_day_count < 7:
        return None
    return baseline


@cached_during_rebuild
def _metric_z_for_day(data: ScoreData, day: date, metric: str) -> dict[str, Any] | None:
    summary = data.summaries.get(day)
    value = getattr(summary, metric, None)
    baseline = _established_baseline(data, day, metric)
    if value is None or baseline is None:
        return None
    metadata = baseline.metadata_json or {}
    value, centre = float(value), float(baseline.median_value)
    if metric == HRV_METRIC:
        if summary.heart_rate_variability_type != metadata.get("hrv_measurement_type"):
            return None
        if value <= 0 or centre <= 0:
            return None
        spread = float(metadata.get("log_spread") or 0)
        deviation = log(value) - log(centre)
    else:
        spread = float(baseline.spread_value or 0)
        deviation = value - centre
    if spread <= 0:
        return None
    return {
        "z": deviation / spread,
        "value": value,
        "baseline": centre,
        "spread": spread,
        "reference_days": baseline.valid_day_count,
        "measurement_type": metadata.get("hrv_measurement_type"),
    }


def _load_recovery_component(data: ScoreData, day: date) -> dict[str, Any] | None:
    cardio = _load_channel_component(data, day, "cardio")
    muscular = _load_channel_component(data, day, "muscular")
    available = [component for component in (cardio, muscular) if component is not None]
    if not available:
        return None
    score = available[0]["score"]
    if len(available) == 2:
        lower, higher = sorted(component["score"] for component in available)
        score = (
            READINESS_V3_CONFIG["affected_load_weight"] * lower
            + READINESS_V3_CONFIG["better_load_weight"] * higher
        )
    return {
        "score": round(score, 1),
        "cardio": cardio,
        "muscular": muscular,
        "available_channels": len(available),
        "valid_strain_days": max(component["reference_days"] for component in available),
        "local_readiness_warnings": _local_muscle_warnings(data, day),
    }


def _load_channel_component(data: ScoreData, day: date, channel: str) -> dict[str, Any] | None:
    exposure = _residual_load_exposure(data, day, channel)
    baseline = _established_baseline(data, day, f"{channel}_residual_exposure")
    if exposure is None or baseline is None:
        return None
    residual, daily_loads = exposure
    centre = float(baseline.median_value)
    spread = float(baseline.spread_value or 0)
    if spread > 0:
        adverse = max(0.0, (residual - centre) / spread)
    elif residual <= centre:
        adverse = 0.0
    else:
        return None
    return {
        "score": round(_interpolate_anchors(adverse, LOAD_SCORE_ANCHORS), 1),
        "residual_exposure": round(residual, 3),
        "daily_loads": [round(value, 3) for value in daily_loads],
        "baseline": round(centre, 3),
        "spread": round(spread, 3),
        "adverse_deviation": round(adverse, 3),
        "reference_days": baseline.valid_day_count,
    }


def _local_muscle_warnings(data: ScoreData, day: date) -> list[dict[str, Any]]:
    current = _local_muscle_residuals(data, day)
    if current is None:
        return []
    history = [
        residuals
        for reference_day in _days_before(day, 60)
        if (residuals := _local_muscle_residuals(data, reference_day)) is not None
    ][-28:]
    if len(history) < 7:
        return []
    warnings = []
    for muscle, exposure in current.items():
        values = [residuals.get(muscle, 0.0) for residuals in history]
        spread = _robust_spread(values)
        if spread <= 0:
            continue
        adverse = (exposure - float(median(values))) / spread
        if adverse > 2:
            warnings.append(
                {
                    "muscle": muscle,
                    "level": "very_reduced" if adverse > 3 else "reduced",
                    "adverse_deviation": round(adverse, 2),
                    "residual_exposure": round(exposure, 2),
                }
            )
    return sorted(warnings, key=lambda item: item["adverse_deviation"], reverse=True)


@cached_during_rebuild
def _local_muscle_residuals(data: ScoreData, day: date) -> dict[str, float] | None:
    if _residual_load_exposure(data, day, "muscular") is None:
        return None
    daily = [_local_muscle_loads(data, day - timedelta(days=offset)) for offset in range(1, 4)]
    weights = RESIDUAL_LOAD_WEIGHTS["muscular"]
    return {
        muscle: sum(weight * loads.get(muscle, 0.0) for weight, loads in zip(weights, daily))
        for muscle in {muscle for loads in daily for muscle in loads}
    }


def _local_muscle_loads(data: ScoreData, day: date) -> dict[str, float]:
    totals: dict[str, float] = {}
    for workout in data.scores[day, "strain"].components["muscular_load"].get("workouts") or []:
        for muscle, points in (workout.get("local_muscle_points") or {}).items():
            totals[muscle] = totals.get(muscle, 0.0) + points
    return totals


def _anomaly_component(
    data: ScoreData,
    day: date,
    autonomic: dict[str, Any] | None,
) -> dict[str, Any]:
    respiratory = _anomaly_group(data, day, RESPIRATORY_SIGNALS)
    temperature = _anomaly_group(data, day, TEMPERATURE_SIGNALS)
    impaired_autonomic = autonomic is not None and autonomic["score"] < 70
    active_groups = respiratory["active"] + temperature["active"]
    penalty, cap, cap_reason = ANOMALY_PENALTIES[active_groups], None, None
    if impaired_autonomic:
        penalty, cap, cap_reason = IMPAIRED_ANOMALY_EFFECTS[active_groups]

    summary = data.summaries.get(day)
    oxygen = summary.oxygen_saturation if summary else None
    severe_oxygen = oxygen is not None and oxygen < 90
    explicit_illness = data.illness.caps_readiness(day) or any(
        context.context_type == "illness" for context in data.contexts.get(day, [])
    )
    anomalies = [*respiratory["signals"], *temperature["signals"]]
    if impaired_autonomic:
        anomalies.append("autonomic_recovery_impaired")
    if explicit_illness:
        cap, cap_reason = 40.0, "explicit_illness"
        if data.illness.carries_over_to(day):
            cap_reason = "illness_logged_yesterday"
        anomalies.append("illness_tag")
    if severe_oxygen:
        cap, cap_reason = 40.0, "severe_oxygen_warning"
        anomalies.append("oxygen_saturation_severe")
    return {
        "penalty": penalty,
        "readiness_cap": cap,
        "cap_reason": cap_reason,
        "anomalies": anomalies,
        "autonomic_impaired": impaired_autonomic,
        "respiratory_group": respiratory,
        "temperature_group": temperature,
        "optional_groups_complete": respiratory["complete"] and temperature["complete"],
    }


def _anomaly_group(
    data: ScoreData,
    day: date,
    signals: tuple[tuple[str, str, str], ...],
) -> dict[str, Any]:
    previous_day = day - timedelta(days=1)
    current = [_crossed_alert(data, day, metric, direction) for metric, direction, _ in signals]
    previous = [
        _crossed_alert(data, previous_day, metric, direction) for metric, direction, _ in signals
    ]
    persistent = any(now and before for now, before in zip(current, previous))
    concordant = len(signals) > 1 and all(current)
    return {
        "active": persistent or concordant,
        "persistent": persistent,
        "current_night_concordant": concordant,
        "signals": [name for (_, _, name), crossed in zip(signals, current) if crossed],
        "complete": None not in current,
    }


@cached_during_rebuild
def _crossed_alert(data: ScoreData, day: date, metric: str, direction: str) -> bool | None:
    baseline = data.baselines.get((day, metric))
    if metric == SKIN_TEMPERATURE:
        value = _mean_skin_temperature(data, day)
    else:
        value = getattr(data.summaries.get(day), metric, None)
    if value is None or baseline is None or baseline.valid_day_count < 7:
        return None
    boundary = baseline.upper_bound if direction == "high" else baseline.lower_bound
    if boundary is None:
        return None
    return value > boundary if direction == "high" else value < boundary


def _readiness_confidence(
    components: dict[str, Any],
    *,
    score_available: bool,
) -> dict[str, Any]:
    sleep = components["sleep_adequacy_debt"]
    autonomic = components["autonomic_recovery"] or {}
    load = components["recent_load_fit"] or {}
    references = (
        autonomic.get("hrv"),
        autonomic.get("rhr"),
        load.get("cardio"),
        load.get("muscular"),
    )
    minimum_reference_days = min(
        (item["reference_days"] for item in references if item is not None), default=0
    )
    supporting_missing = sum(
        (
            sleep["continuity"] is None,
            autonomic.get("available_metrics", 0) < 2,
            load.get("available_channels", 0) < 2,
            not components["illness_anomaly_context"]["optional_groups_complete"],
            sleep["missing_sleep_nights_7d"] > 0,
        )
    )
    if not score_available:
        phase = "provisional" if minimum_reference_days else "missing"
        level, data_quality = "calibrating", "weak"
    elif minimum_reference_days >= 28 and supporting_missing == 0:
        level, phase, data_quality = "high", "personalized", "strong"
    elif minimum_reference_days >= 14 or supporting_missing <= 1:
        level, phase, data_quality = "moderate", "calibrating", "moderate"
    else:
        level, phase, data_quality = "low", "provisional", "weak"
    return {
        "level": level,
        "phase": phase,
        "data_quality": data_quality,
        "minimum_reference_days": minimum_reference_days,
        "supporting_inputs_missing": supporting_missing,
    }


def _readiness_reasons(
    components: dict[str, Any],
    caps: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    reasons = []
    if caps:
        message = next(
            (ILLNESS_CAP_MESSAGES[cap["reason"]] for cap in caps if cap["reason"] in ILLNESS_CAP_MESSAGES),
            "A severe recovery signal capped readiness.",
        )
        reasons.append(_reason("readiness_cap", "high", message))
    if components["illness_anomaly_context"]["penalty"] > 0:
        reasons.append(
            _reason(
                "readiness_anomaly_modifier",
                "high",
                "Persistent or concordant recovery signals reduced readiness.",
            )
        )
    for key in ("sleep_adequacy_debt", "autonomic_recovery"):
        score = components[key]["score"]
        if score < 70:
            reasons.append(_reason(f"readiness_{key}_low", "medium", f"{key} reduced readiness."))
        elif score >= 90:
            reasons.append(
                _reason(f"readiness_{key}_strong", "low", f"{key} supported readiness.", "positive")
            )
    load = components["recent_load_fit"]
    if load["score"] < READINESS_V3_CONFIG["load_neutral_score"]:
        reasons.append(
            _reason("readiness_recent_load_fit_low", "medium", "Recent load reduced readiness.")
        )
    if load["local_readiness_warnings"]:
        reasons.append(
            _reason(
                "readiness_local_muscular_warning",
                "medium",
                "One or more muscle groups still carry elevated residual load.",
            )
        )
    return reasons[:4]
