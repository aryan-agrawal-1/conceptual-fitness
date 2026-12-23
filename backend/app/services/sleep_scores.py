from __future__ import annotations

from collections.abc import Iterator
from datetime import date, datetime, timedelta
from statistics import median
from typing import Any

from app.models import DailyScore, ScoreStatus, SleepSession
from app.services.health_dates import age_on
from app.services.hrv import hrv_value_of_type
from app.services.score_baselines import _mean_skin_temperature
from app.services.score_data import ScoreData, cached_during_rebuild
from app.services.score_helpers import (
    _apply_caps,
    _cap,
    _circular_mean_minutes,
    _circular_minutes_diff,
    _clamp,
    _comparable_datetime,
    _core_sleep_need_minutes,
    _day_type,
    _days_before,
    _interpolate_anchors,
    _local_minute,
    _main_sleep,
    _reason,
    _robust_spread,
    _save_score,
    _sleep_efficiency,
    _sleep_period_minutes,
    _sleep_source_signature,
)


SLEEP_V3_CONFIG = {
    "behavioural_weights": {
        "duration": 0.45,
        "regularity": 0.20,
        "continuity": 0.25,
        "timing": 0.10,
    },
    "behavioural_share_with_stages": 0.95,
    "stage_weight": 0.05,
    "missing_one_optional_cap": 97.0,
    "missing_both_optional_cap": 95.0,
}

DURATION_SCORE_ANCHORS = [
    (0, 100),
    (15, 97),
    (30, 94),
    (60, 84),
    (90, 70),
    (120, 55),
    (180, 30),
    (240, 10),
    (300, 0),
]

REGULARITY_SCORE_ANCHORS = [
    (0, 100),
    (15, 100),
    (30, 95),
    (60, 85),
    (90, 70),
    (120, 50),
    (180, 20),
    (240, 0),
]

CONTINUITY_SCORE_ANCHORS = [
    (0, 100),
    (10, 100),
    (20, 95),
    (30, 85),
    (40, 70),
    (50, 50),
    (60, 30),
    (90, 0),
]

TIMING_SCORE_ANCHORS = [
    (0, 100),
    (15, 100),
    (30, 95),
    (60, 85),
    (90, 70),
    (120, 50),
    (180, 0),
]

PHYSIOLOGY_SCORE_PENALTIES = {100: 0.0, 80: 3.0, 60: 6.0, 40: 9.0}

PHYSIOLOGY_GROUPS = {
    "autonomic": ("heart_rate_variability", "resting_heart_rate"),
    "respiratory": ("respiratory_rate", "oxygen_saturation"),
    "temperature": ("skin_temperature_variation",),
}
PHYSIOLOGY_SCORES = (100.0, 80.0, 60.0, 40.0)
PHYSIOLOGY_DETAIL_KEYS = {
    "hrv": "heart_rate_variability",
    "rhr": "resting_heart_rate",
    "respiratory_rate": "respiratory_rate",
    "spo2": "oxygen_saturation",
    "temperature": "skin_temperature_variation",
}


def _upsert_sleep_score(data: ScoreData, day: date) -> DailyScore:
    sleep = _scorable_main_sleep(data, day)
    if sleep is None:
        return _save_score(
            data,
            day,
            "sleep",
            status=ScoreStatus.waiting_for_sleep,
            reasons=[
                _reason(
                    "waiting_for_main_sleep",
                    "info",
                    "Sleep score is waiting for the main sleep session ending on this day.",
                )
            ],
        )

    core_need = _core_sleep_need_minutes(data.profile, day)
    achieved = _valid_sleep_achieved_minutes(data, day, sleep)
    reference = _sleep_timing_reference(data, day)
    start_minute = _local_minute(data.profile, sleep.start_time)
    end_minute = _local_minute(data.profile, sleep.end_time)
    components = {
        "duration": _duration_score(achieved, core_need),
        "regularity": reference and _regularity_score(start_minute, end_minute, reference),
        "continuity": _continuity_score(sleep, age=age_on(data.profile, day)),
        "timing": reference and _timing_score(start_minute, end_minute, reference),
        "physiology": _sleep_physiology_score(data, day),
        "stages": _stage_score(data, day, sleep),
    }
    scored_components = {**components}
    if _timing_duplicates_regularity(components["regularity"], components["timing"]):
        scored_components["timing"] = None
        components["timing"] |= {
            "excluded_from_score": True,
            "exclusion_reason": "duplicates_regularity_without_latency",
        }
    inputs = {
        "main_sleep_id": sleep.id,
        "core_sleep_need_minutes": core_need,
        "valid_sleep_achieved_minutes": achieved,
    }
    supporting = [scored_components[key] for key in ("regularity", "continuity", "timing")]
    if supporting.count(None) > 1:
        return _save_score(
            data,
            day,
            "sleep",
            status=ScoreStatus.missing_data,
            data_quality="weak",
            components=components,
            inputs=inputs,
            reasons=[
                _reason(
                    "insufficient_sleep_components",
                    "info",
                    "A sleep score needs duration and at least two other core sleep components.",
                )
            ],
        )

    physiology, stages = components["physiology"], components["stages"]
    core_score = _behavioural_core_score(scored_components)
    stage_adjusted_score = _stage_adjusted_sleep_score(core_score, stages)
    physiology_penalty = PHYSIOLOGY_SCORE_PENALTIES[physiology["score"]] if physiology else 0.0
    value, caps = _apply_caps(
        _clamp(stage_adjusted_score - physiology_penalty, 0.0, 100.0),
        _sleep_caps(components),
    )
    phase = _sleep_confidence_phase(components)
    return _save_score(
        data,
        day,
        "sleep",
        value=value,
        status=ScoreStatus.scored,
        confidence_phase=phase,
        data_quality={"personalized": "strong", "calibrating": "moderate"}.get(phase, "weak"),
        components=components,
        inputs={
            **inputs,
            "main_sleep_minutes": sleep.minutes_asleep,
            "valid_nap_minutes": max(0, achieved - sleep.minutes_asleep),
            "behavioural_core": round(core_score, 2),
            "stage_adjusted_score": round(stage_adjusted_score, 2),
            "physiology_penalty": physiology_penalty,
            "caps_applied": caps,
            "algorithm_config": SLEEP_V3_CONFIG,
        },
        reasons=_sleep_reasons(components, caps),
    )


def _sleep_caps(components: dict[str, Any]) -> list[dict[str, Any]]:
    caps = []
    missing_optional_count = [components["physiology"], components["stages"]].count(None)
    if missing_optional_count == 2:
        caps.append(
            _cap("missing_physiology_and_stages", SLEEP_V3_CONFIG["missing_both_optional_cap"])
        )
    elif missing_optional_count == 1:
        caps.append(
            _cap("missing_optional_sleep_evidence", SLEEP_V3_CONFIG["missing_one_optional_cap"])
        )
    shortfall = components["duration"]["shortfall_minutes"]
    if shortfall >= 300:
        caps.append(_cap("duration_shortfall_5h", 20.0))
    elif shortfall >= 240:
        caps.append(_cap("duration_shortfall_4h", 30.0))
    elif shortfall >= 180:
        caps.append(_cap("duration_shortfall_3h", 45.0))
    if components["continuity"].get("severe_fragmentation"):
        caps.append(_cap("severe_fragmentation", 50.0))
    return caps


def _behavioural_core_score(components: dict[str, Any]) -> float:
    numerator = 0.0
    denominator = 0.0
    for key, weight in SLEEP_V3_CONFIG["behavioural_weights"].items():
        if components[key] is not None:
            numerator += components[key]["score"] * weight
            denominator += weight
    return round(numerator / denominator, 1)


def _duration_score(minutes: int, target: int) -> dict[str, Any]:
    shortfall = max(0, target - minutes)
    return {
        "score": round(_interpolate_anchors(shortfall, DURATION_SCORE_ANCHORS), 1),
        "minutes": minutes,
        "core_sleep_need_minutes": target,
        "allowance_minutes": 0,
        "shortfall_minutes": shortfall,
        "unusually_long": minutes > target + 120,
    }


def _stage_adjusted_sleep_score(behavioural_core: float, stages: dict[str, Any] | None) -> float:
    if stages is None:
        return behavioural_core
    return (
        SLEEP_V3_CONFIG["behavioural_share_with_stages"] * behavioural_core
        + SLEEP_V3_CONFIG["stage_weight"] * stages["score"]
    )


def _regularity_score(
    start_minute: int,
    end_minute: int,
    reference: dict[str, Any],
) -> dict[str, Any]:
    start_diff = _circular_minutes_diff(start_minute, reference["start_minute"])
    end_diff = _circular_minutes_diff(end_minute, reference["end_minute"])
    avg_diff = (start_diff + end_diff) / 2
    return {
        "score": round(_interpolate_anchors(avg_diff, REGULARITY_SCORE_ANCHORS), 1),
        "average_drift_minutes": round(avg_diff, 1),
        "bedtime_drift_minutes": round(start_diff, 1),
        "wake_time_drift_minutes": round(end_diff, 1),
        "start_minute": start_minute,
        "end_minute": end_minute,
        "reference_nights": reference["count"],
        "reference_day_type": reference["day_type"],
        "established": reference["count"] >= 7,
    }


def _continuity_score(sleep: SleepSession, *, age: int | None = None) -> dict[str, Any] | None:
    awake = sleep.minutes_awake
    if awake is None:
        return None
    efficiency = _sleep_efficiency(sleep)
    long_awakenings = _long_awakening_count(sleep)
    caps: list[dict[str, Any]] = []
    if efficiency is not None:
        if efficiency < 0.65:
            caps.append(_cap("maintenance_efficiency_below_65", 15.0))
        elif efficiency < 0.75:
            caps.append(_cap("maintenance_efficiency_below_75", 30.0))
        elif efficiency < 0.85:
            caps.append(_cap("maintenance_efficiency_below_85", 65.0))
    if long_awakenings is not None:
        if long_awakenings >= 4:
            caps.append(_cap("four_or_more_long_awakenings", 45.0))
        elif long_awakenings >= 3:
            caps.append(_cap("three_long_awakenings", 70.0))
        elif long_awakenings == 2 and (age is None or age < 65):
            caps.append(_cap("two_long_awakenings", 85.0))
    score, _ = _apply_caps(_interpolate_anchors(awake, CONTINUITY_SCORE_ANCHORS), caps)
    return {
        "score": round(score, 1),
        "maintenance_efficiency": round(efficiency, 3) if efficiency is not None else None,
        "waso_minutes": awake,
        "long_awakenings_over_5_minutes": long_awakenings,
        "caps_applied": caps,
        "severe_fragmentation": awake >= 90
        or (efficiency is not None and efficiency < 0.65)
        or (long_awakenings is not None and long_awakenings >= 4),
    }


def _timing_score(
    start_minute: int,
    end_minute: int,
    reference: dict[str, Any],
) -> dict[str, Any]:
    drift = _circular_minutes_diff(
        _circular_midpoint(start_minute, end_minute),
        _circular_midpoint(reference["start_minute"], reference["end_minute"]),
    )
    score = round(_interpolate_anchors(drift, TIMING_SCORE_ANCHORS), 1)
    return {
        "score": score,
        "sleep_latency_minutes": None,
        "alignment_score": score,
        "midsleep_alignment_drift_minutes": round(drift, 1),
        "reference_nights": reference["count"],
    }


def _circular_midpoint(start_minute: float, end_minute: float) -> float:
    duration = (end_minute - start_minute) % 1440
    return (start_minute + duration / 2) % 1440


def _timing_duplicates_regularity(
    regularity: dict[str, Any] | None,
    timing: dict[str, Any] | None,
) -> bool:
    if regularity is None or timing is None:
        return False
    timing_drift = timing["midsleep_alignment_drift_minutes"]
    return abs(regularity["average_drift_minutes"] - timing_drift) <= 0.1


def _sleep_physiology_score(data: ScoreData, day: date) -> dict[str, Any] | None:
    summary = data.summaries.get(day)
    if summary is None:
        return None
    signals = _physiology_signals(data, day, summary.heart_rate_variability)
    if all(value is None for value in signals.values()):
        return None
    previous_day = day - timedelta(days=1)
    previous_hrv = hrv_value_of_type(
        data.summaries.get(previous_day), summary.heart_rate_variability_type
    )
    current = _abnormal_signals(data, day, signals)
    previous = _abnormal_signals(
        data, day, _physiology_signals(data, previous_day, previous_hrv)
    )
    abnormal_groups: list[str] = []
    for group, metrics in PHYSIOLOGY_GROUPS.items():
        persistent = any(current[metric] and previous[metric] for metric in metrics)
        paired = sum(current[metric] for metric in metrics) >= 2
        if persistent or paired:
            abnormal_groups.append(group)
    oxygen = signals["oxygen_saturation"]
    if oxygen is not None and oxygen < 90 and "respiratory" not in abnormal_groups:
        abnormal_groups.append("respiratory")
    signal_details: dict[str, dict[str, Any]] = {}
    for output_key, metric in PHYSIOLOGY_DETAIL_KEYS.items():
        if signals[metric] is not None:
            baseline = data.baselines.get((day, metric))
            signal_details[output_key] = {
                "value": signals[metric],
                "baseline": baseline.median_value if baseline else None,
                "crossed_alert_boundary": current[metric],
            }
    return {
        "score": PHYSIOLOGY_SCORES[len(abnormal_groups)],
        "abnormal_groups": abnormal_groups,
        "signal_crossings": current,
        "available_signals": [key for key, value in signals.items() if value is not None],
        **signal_details,
    }


def _physiology_signals(data: ScoreData, day: date, hrv: float | None) -> dict[str, float | None]:
    summary = data.summaries.get(day)
    return {
        "heart_rate_variability": hrv,
        "resting_heart_rate": summary.resting_heart_rate if summary else None,
        "respiratory_rate": summary.respiratory_rate if summary else None,
        "oxygen_saturation": summary.oxygen_saturation if summary else None,
        "skin_temperature_variation": _mean_skin_temperature(data, day),
    }


def _abnormal_signals(
    data: ScoreData,
    baseline_day: date,
    signals: dict[str, float | None],
) -> dict[str, bool]:
    return {
        metric: value is not None and _sleep_signal_abnormal(data, baseline_day, metric, value)
        for metric, value in signals.items()
    }


def _sleep_signal_abnormal(
    data: ScoreData,
    baseline_day: date,
    metric: str,
    value: float,
) -> bool:
    if metric == "oxygen_saturation" and value < 94:
        return True
    baseline = data.baselines.get((baseline_day, metric))
    if baseline is None or baseline.median_value is None:
        return False
    below = baseline.lower_bound is not None and value < baseline.lower_bound
    above = baseline.upper_bound is not None and value > baseline.upper_bound
    if metric in {"heart_rate_variability", "oxygen_saturation"}:
        return below
    if metric in {"resting_heart_rate", "respiratory_rate"}:
        return above
    return below or above


def _stage_score(data: ScoreData, day: date, sleep: SleepSession) -> dict[str, Any] | None:
    stages = _validated_stage_minutes(sleep)
    if stages is None:
        return None
    rem, deep, coverage = stages
    rem_pct = rem / sleep.minutes_asleep
    deep_pct = deep / sleep.minutes_asleep
    source_signature = _sleep_source_signature(data, sleep)
    references = _stage_references(data, day, source_signature)
    if len(references) < 14:
        return None
    rem_deltas = _spread_deltas(rem_pct, [rem_share for rem_share, _ in references])
    deep_deltas = _spread_deltas(deep_pct, [deep_share for _, deep_share in references])
    rem_delta, deep_delta = abs(rem_deltas[-1]), abs(deep_deltas[-1])
    persistent = _persistent_deviation(rem_deltas) or _persistent_deviation(deep_deltas)
    implausible = _stage_shares_implausible(age_on(data.profile, day), rem_pct, deep_pct)
    if persistent:
        score = 40.0
    elif implausible or max(rem_delta, deep_delta) > 3 or min(rem_delta, deep_delta) > 2:
        score = 60.0
    elif max(rem_delta, deep_delta) > 2:
        score = 80.0
    else:
        score = 100.0
    return {
        "score": score,
        "rem_minutes": rem,
        "deep_minutes": deep,
        "rem_percent": round(rem_pct, 3),
        "deep_percent": round(deep_pct, 3),
        "timeline_coverage": round(coverage, 3),
        "reference_nights": len(references),
        "rem_spread_delta": round(rem_delta, 2),
        "deep_spread_delta": round(deep_delta, 2),
        "persistent_deviation": persistent,
        "age_plausibility_cap": implausible,
        "source_stable": source_signature is not None,
    }


def _stage_shares_implausible(age: int | None, rem_pct: float, deep_pct: float) -> bool:
    if age is None or age < 13:
        return False
    if age <= 17:
        return rem_pct <= 0.10 or deep_pct <= 0.05
    if age <= 64:
        return rem_pct >= 0.41 or deep_pct <= 0.05
    return rem_pct >= 0.41


def _spread_deltas(current: float, reference: list[float]) -> list[float]:
    centre = float(median(reference))
    spread = _robust_spread(reference) or max(abs(centre) * 0.08, 0.01)
    return [(value - centre) / spread for value in (*reference[-2:], current)]


def _persistent_deviation(deltas: list[float]) -> bool:
    return min(deltas) > 2 or max(deltas) < -2


def _stage_intervals(sleep: SleepSession) -> Iterator[tuple[datetime, datetime, str] | None]:
    for item in sleep.stages or []:
        stage_type = str(item.get("type") or item.get("stage") or "").lower()
        start = _parse_stage_datetime(item.get("startTime"))
        end = _parse_stage_datetime(item.get("endTime"))
        valid = start is not None and end is not None and end > start
        yield (start, end, stage_type) if valid else None


def _validated_stage_minutes(sleep: SleepSession) -> tuple[float, float, float] | None:
    expected_period = sleep.minutes_in_sleep_period
    expected_sleep = sleep.minutes_asleep
    if not expected_period or not expected_sleep or expected_period <= 0 or expected_sleep <= 0:
        return None
    session_start = _comparable_datetime(sleep.start_time)
    session_end = _comparable_datetime(sleep.end_time)
    intervals: list[tuple[datetime, datetime, str]] = []
    for interval in _stage_intervals(sleep):
        if interval is None:
            return None
        start, end, _ = interval
        if _comparable_datetime(start) < session_start or _comparable_datetime(end) > session_end:
            return None
        intervals.append(interval)
    intervals.sort(key=lambda item: item[0])
    if any(current[1] > nxt[0] for current, nxt in zip(intervals, intervals[1:])):
        return None
    covered = sum((end - start).total_seconds() / 60 for start, end, _ in intervals)
    coverage = covered / expected_period
    if coverage < 0.90:
        return None
    rem = deep = staged_sleep = 0.0
    for start, end, stage_type in intervals:
        minutes = (end - start).total_seconds() / 60
        if "wake" not in stage_type:
            staged_sleep += minutes
        if "rem" in stage_type:
            rem += minutes
        if "deep" in stage_type or "slow" in stage_type:
            deep += minutes
    if abs(staged_sleep - expected_sleep) > max(expected_sleep * 0.10, 30):
        return None
    return (rem, deep, coverage) if rem > 0 and deep > 0 else None


def _parse_stage_datetime(value: Any) -> datetime | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def _sleep_timing_reference(data: ScoreData, day: date) -> dict[str, Any] | None:
    day_type = _day_type(day)
    comparable = [
        minutes
        for candidate_day in _days_before(day, 60)
        if _day_type(candidate_day) == day_type
        and (minutes := _longest_sleep_minutes(data, candidate_day)) is not None
    ][-28:]
    if not comparable:
        return None
    start_minutes, end_minutes = zip(*comparable)
    return {
        "start_minute": _circular_mean_minutes(start_minutes),
        "end_minute": _circular_mean_minutes(end_minutes),
        "count": len(comparable),
        "day_type": day_type,
    }


@cached_during_rebuild
def _longest_sleep_minutes(data: ScoreData, day: date) -> tuple[int, int] | None:
    longest = max(
        filter(_valid_main_sleep, data.sleeps.get(day, [])),
        key=lambda sleep: sleep.minutes_asleep,
        default=None,
    )
    if longest is None:
        return None
    return (
        _local_minute(data.profile, longest.start_time),
        _local_minute(data.profile, longest.end_time),
    )


def _scorable_main_sleep(data: ScoreData, day: date) -> SleepSession | None:
    sleep = _main_sleep(data, day)
    return sleep if sleep is not None and _valid_main_sleep(sleep) else None


def _valid_main_sleep(sleep: SleepSession) -> bool:
    if (
        sleep.minutes_asleep is None
        or sleep.minutes_asleep <= 0
        or sleep.end_time <= sleep.start_time
    ):
        return False
    period = _sleep_period_minutes(sleep)
    return period > 0 and sleep.minutes_asleep <= period + max(30, period * 0.10)


def _valid_sleep_achieved_minutes(data: ScoreData, day: date, main_sleep: SleepSession) -> int:
    accepted = [main_sleep]
    for candidate in sorted(data.sleeps.get(day, []), key=lambda sleep: sleep.start_time):
        overlaps = any(
            candidate.start_time < sleep.end_time and candidate.end_time > sleep.start_time
            for sleep in accepted
        )
        if candidate.id != main_sleep.id and _valid_main_sleep(candidate) and not overlaps:
            accepted.append(candidate)
    return sum(sleep.minutes_asleep for sleep in accepted)


def _long_awakening_count(sleep: SleepSession) -> int | None:
    intervals = [interval for interval in _stage_intervals(sleep) if interval is not None]
    asleep = [index for index, (_, _, stage) in enumerate(intervals) if "wake" not in stage]
    if not asleep:
        return None
    return sum(
        "wake" in stage and (end - start).total_seconds() / 60 > 5
        for start, end, stage in intervals[asleep[0] : asleep[-1]]
    )


def _stage_references(
    data: ScoreData,
    day: date,
    source_signature: tuple[str, str] | None,
) -> list[tuple[float, float]]:
    references: list[tuple[float, float]] = []
    for previous_day in _days_before(day, 60):
        sleep = _main_sleep(data, previous_day)
        if sleep is None or not sleep.minutes_asleep:
            continue
        if source_signature not in (None, _sleep_source_signature(data, sleep)):
            continue
        shares = _stage_shares(data, sleep)
        if shares is not None:
            references.append(shares)
    return references[-28:]


@cached_during_rebuild
def _stage_shares(data: ScoreData, sleep: SleepSession) -> tuple[float, float] | None:
    stages = _validated_stage_minutes(sleep)
    if stages is None:
        return None
    rem, deep, _ = stages
    return rem / sleep.minutes_asleep, deep / sleep.minutes_asleep


def _sleep_confidence_phase(components: dict[str, Any]) -> str:
    regularity, stages = components["regularity"], components["stages"]
    if regularity is None or components["continuity"] is None or not regularity["established"]:
        return "provisional"
    if (
        regularity["reference_nights"] >= 28
        and components["physiology"] is not None
        and stages is not None
        and stages["source_stable"]
    ):
        return "personalized"
    return "calibrating"


def _sleep_reasons(
    components: dict[str, Any],
    caps: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    reasons = []
    for key, component in components.items():
        if component is None or component.get("excluded_from_score"):
            continue
        if component["score"] < 70:
            reasons.append(
                _reason(f"sleep_{key}_low", "medium", f"Sleep {key} was below target.")
            )
        elif component["score"] >= 90:
            reasons.append(
                _reason(
                    f"sleep_{key}_strong", "low", f"Sleep {key} supported recovery.", "positive"
                )
            )
    reasons = reasons[:3]
    if not caps:
        return reasons
    evidence_only = all(
        cap["reason"] in {"missing_optional_sleep_evidence", "missing_physiology_and_stages"}
        for cap in caps
    )
    if evidence_only:
        severity = "info"
        message = "Missing optional evidence limited the highest supported sleep score."
    else:
        severity = "high"
        message = "A severe sleep shortfall or fragmented night capped the score."
    return [_reason("sleep_score_capped", severity, message), *reasons]
