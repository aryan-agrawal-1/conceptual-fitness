from __future__ import annotations

from collections import defaultdict
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta
from statistics import mean
from typing import Any

from fastapi import APIRouter, HTTPException, Query
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.models import DailyScore, SleepSession, UserProfile
from app.services.detail_payloads import (
    PERIOD_ADJECTIVES,
    Period,
    attributes,
    average,
    band,
    baseline_relation,
    component_averages,
    component_items,
    date_range,
    latest_score,
    nested,
    number,
    rounded,
    score_coverage,
    score_payload,
    score_quality,
    score_status,
    score_value,
    scored,
    status_counts,
    to_float,
)
from app.services.detail_scores import (
    DETAIL_SCORE_FIELDS,
    base_sleep_need_minutes,
    daily_scores,
    score_values_by_type,
    sleep_sessions as sleep_session_rows,
    sleep_targets_by_date,
)
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    timezone_for_profile,
)


router = APIRouter()

SLEEP_STAGE_ORDER = ("AWAKE", "LIGHT", "DEEP", "REM")
SLEEP_COMPONENTS = {
    "duration": ("Duration", 0.4275),
    "regularity": ("Regularity", 0.19),
    "continuity": ("Continuity", 0.2375),
    "timing": ("Timing", 0.095),
    "physiology": ("Physiology", 0.0),
    "stages": ("Stages", 0.05),
}
NO_SLEEP_GUIDANCE = (
    "Sleep detail will appear after a main sleep session is available for this period."
)
NIGHT_GUIDANCE = {
    "good": (
        "This sleep was enough to support recovery. "
        "Keep the next night consistent to protect the trend."
    ),
    "fair": (
        "This sleep covered part of the need. "
        "Watch accumulated debt before adding extra strain."
    ),
    "low": "Sleep was limited or disrupted. Bias toward recovery and an earlier wind-down tonight.",
    None: "Use sleep duration, timing, and continuity together before judging the night.",
}
PERIOD_GUIDANCE = (
    "Use the pattern of target-met nights and sleep debt "
    "to judge whether your routine is supporting recovery."
)


@dataclass(frozen=True)
class SleepPeriod(Period):
    profile: UserProfile
    targets: dict[date, int]
    sleeps: dict[date, SleepSession]
    scores: list[DailyScore]

    @property
    def latest_sleep(self) -> SleepSession | None:
        return self.sleeps[max(self.sleeps)] if self.sleeps else None


@router.get("/sleep/detail")
def sleep_detail(
    session: DbSession,
    user: CurrentUser,
    start: date | None = Query(default=None),
    end: date | None = Query(default=None),
    selected_date: date | None = Query(default=None, alias="date"),
    timeframe: str | None = Query(default=None, pattern="^(day|week|month|year)$"),
) -> dict[str, object]:
    if selected_date is not None or timeframe is not None or start is None or end is None:
        profile = get_or_create_profile(session, user.id)
        anchor = selected_date or local_date_for_profile(profile)
        return _sleep_score_detail(session, profile, Period.containing(anchor, timeframe or "week"))

    if end < start:
        raise HTTPException(status_code=422, detail="end must be on or after start")

    profile = get_or_create_profile(session, user.id)
    sessions = sleep_session_rows(session, user.id, start, end, stages_from=start)
    sleeps = main_sleeps_by_date(sessions)
    score_fields = (*DETAIL_SCORE_FIELDS, "value_unit", "inputs", "computed_at")
    scores = {
        score.score_date: score
        for score in daily_scores(session, user.id, "sleep", start, end, fields=score_fields)
    }
    nights = [sleeps[day] for day in sorted(sleeps)]
    current = nights[-1] if nights else None
    previous = nights[-2] if len(nights) >= 2 else None
    current_score = scores.get(current.civil_date) if current else None
    series = [
        _sleep_series_point(day, profile, sleeps.get(day), scores.get(day))
        for day in date_range(start, end)
    ]

    return {
        "range": {"start": start, "end": end},
        "current": {**_sleep_session_payload(profile, current), "stages": current.stages}
        if current
        else None,
        "previous": _sleep_session_payload(profile, previous) if previous else None,
        "score": {
            "date": current_score.score_date,
            **score_payload(current_score),
            "value": rounded(current_score.value),
        }
        if current_score
        else None,
        "consistency": _sleep_consistency_payload(current_score),
        "trend": _sleep_trend_payload(current, previous, series),
        "series": series,
        "sessions": [_sleep_session_payload(profile, item) for item in sessions],
    }


@router.get("/sleep")
def sleep_sessions(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    sessions = session.scalars(
        select(SleepSession)
        .where(
            SleepSession.user_id == user.id,
            SleepSession.civil_date >= start,
            SleepSession.civil_date <= end,
        )
        .order_by(SleepSession.start_time)
    ).all()
    return [
        {
            "start_time": item.start_time,
            "end_time": item.end_time,
            "date": item.civil_date,
            **attributes(
                item,
                "minutes_asleep",
                "minutes_awake",
                "minutes_in_sleep_period",
                "stages_summary",
                "is_main_sleep",
            ),
        }
        for item in sessions
    ]


def main_sleeps_by_date(sessions: list[SleepSession]) -> dict[date, SleepSession]:
    nights: dict[date, list[SleepSession]] = defaultdict(list)
    for item in sessions:
        nights[item.civil_date].append(item)
    return {
        day: max(
            [item for item in items if item.is_main_sleep] or items,
            key=lambda sleep: sleep.minutes_asleep or _time_in_bed_minutes(sleep),
        )
        for day, items in nights.items()
    }


def sleep_period_stats(
    profile: UserProfile,
    targets: dict[date, int],
    sleeps: dict[date, SleepSession],
) -> dict[str, object]:
    nights = [
        (sleep.minutes_asleep, targets[day])
        for day, sleep in sleeps.items()
        if sleep.minutes_asleep is not None
    ]
    return {
        "average_sleep_minutes": round(mean(minutes for minutes, _ in nights), 1)
        if nights
        else None,
        "target_sleep_minutes": round(mean(target for _, target in nights), 1)
        if nights
        else base_sleep_need_minutes(profile),
        "target_met_nights": sum(minutes >= target for minutes, target in nights),
        "slept_nights": len(nights),
        "sleep_debt_minutes": sum(max(0, target - minutes) for minutes, target in nights),
    }


def sleep_stages_summary(sleep: SleepSession) -> list[dict[str, object]]:
    stages = _timed_stages(sleep)
    if stages and _covers_sleep(sleep, stages):
        return _stage_totals((stage, minutes, 1) for stage, _, _, minutes in stages)
    provider_stages = {}
    for item in sleep.stages_summary:
        stage = item.get("type") or item.get("stage")
        if stage:
            minutes, count = item.get("minutes"), item.get("count")
            provider_stages.setdefault(
                (str(stage).upper(), str(minutes), str(count)),
                (str(stage).upper(), to_float(minutes) or 0, int(to_float(count) or 0)),
            )
    return _stage_totals(provider_stages.values())


def _sleep_score_detail(
    session: DbSession,
    profile: UserProfile,
    requested: Period,
) -> dict[str, object]:
    user_id = profile.user_id
    start, end = requested.start, requested.end
    context_start = start - timedelta(days=6) if requested.is_day else start
    context_sessions = sleep_session_rows(session, user_id, context_start, end, stages_from=start)
    context_sleeps = main_sleeps_by_date(context_sessions)
    strain_values = score_values_by_type(
        session, user_id, ("strain",), context_start - timedelta(days=1), end
    )["strain"]
    targets = sleep_targets_by_date(session, user_id, profile, strain_values, context_start, end)
    period = SleepPeriod(
        **requested.heading(),
        profile=profile,
        targets=targets,
        sleeps={day: sleep for day, sleep in context_sleeps.items() if day >= start},
        scores=daily_scores(session, user_id, "sleep", start, end),
    )
    latest = latest_score(period.scores)
    stats = sleep_period_stats(profile, targets, period.sleeps)

    return {
        **period.heading(),
        "summary": _sleep_detail_summary(period, latest, stats),
        "chart": _sleep_detail_chart(period),
        "components": {
            "items": component_items(
                latest, SLEEP_COMPONENTS, _sleep_component_message, _sleep_component_detail
            ),
            "average_items": [
                {**item, "weight": SLEEP_COMPONENTS[item["key"]][1]}
                for item in component_averages(period.scores, SLEEP_COMPONENTS)
            ],
        },
        "context": _sleep_detail_context(period, latest, stats, context_sleeps),
        "guidance": {"message": _sleep_guidance(period, latest)},
        "reasons": latest.reasons if latest else [],
        "sessions": [
            _sleep_session_payload(profile, item)
            for item in context_sessions
            if item.civil_date >= start
        ],
        "data_quality": {
            **score_coverage(period.scores, period),
            "status_counts": status_counts(period.scores),
        },
    }


def _sleep_detail_summary(
    period: SleepPeriod,
    latest: DailyScore | None,
    stats: dict[str, object],
) -> dict[str, object]:
    score_values = [score.value for score in scored(period.scores)]
    average_score = rounded(average(score_values), 1)
    primary = latest.value if period.is_day and latest else average_score
    summary: dict[str, object] = {
        "title": "Last night's sleep"
        if period.is_day
        else f"{PERIOD_ADJECTIVES[period.timeframe]} sleep",
        "primary_value": primary,
        "average_score": average_score,
        "latest_score": score_value(latest),
        "sleep_band": _sleep_band(primary),
        "status": score_status(latest),
        "valid_days": len(score_values),
        "period_days": period.day_count,
        **stats,
    }
    if period.is_day:
        sleep = period.latest_sleep
        summary.update(
            {
                "sleep_minutes": sleep.minutes_asleep if sleep else None,
                "target_sleep_minutes": period.targets[period.start],
                **_sleep_clock_times(period.profile, sleep),
                "data_quality": score_quality(latest),
            }
        )
    return summary


def _sleep_detail_chart(period: SleepPeriod) -> dict[str, object]:
    if period.is_day:
        sleep = period.latest_sleep
        return {
            "kind": "stage_timeline",
            "points": _sleep_stage_timeline(period.profile, sleep) if sleep else [],
            "stage_summary": sleep_stages_summary(sleep) if sleep else [],
        }
    if period.timeframe == "year":
        return {
            "kind": "monthly_sleep_bars",
            "points": [_sleep_month_point(period, month) for month in range(1, 13)],
        }
    scores = {score.score_date: score for score in period.scores}
    return {
        "kind": "weekly_sleep_pattern" if period.timeframe == "week" else "daily_sleep_bars",
        "points": [
            _sleep_daily_chart_point(
                period.profile, day, period.targets[day], period.sleeps.get(day), scores.get(day)
            )
            for day in period.days
        ],
    }


def _sleep_month_point(period: SleepPeriod, month: int) -> dict[str, object]:
    sleeps = {day: sleep for day, sleep in period.sleeps.items() if day.month == month}
    values = [score.value for score in scored(period.scores) if score.score_date.month == month]
    stats = sleep_period_stats(period.profile, period.targets, sleeps)
    return {
        "month_start_date": date(period.start.year, month, 1),
        "average_sleep_minutes": stats["average_sleep_minutes"],
        "target_sleep_minutes": stats["target_sleep_minutes"],
        "target_met_nights": stats["target_met_nights"],
        "sleep_debt_minutes": stats["sleep_debt_minutes"],
        "average_score": rounded(average(values), 1),
        "scored_days": len(values),
    }


def _sleep_daily_chart_point(
    profile: UserProfile,
    day: date,
    target: int,
    sleep: SleepSession | None,
    score: DailyScore | None,
) -> dict[str, object]:
    minutes = sleep.minutes_asleep if sleep else None
    return {
        "date": day,
        **_sleep_clock_times(profile, sleep),
        "sleep_start_minute": _local_minute(profile, sleep.start_time) if sleep else None,
        "sleep_end_minute": _local_minute(profile, sleep.end_time) if sleep else None,
        "duration_minutes": minutes,
        "target_sleep_minutes": target,
        "sleep_debt_minutes": max(0, target - minutes) if minutes is not None else None,
        "target_met": minutes is not None and minutes >= target,
        "score": rounded(score_value(score)),
        "sleep_band": _sleep_band(score_value(score)),
        "data_quality": score_quality(score, "weak" if sleep else "missing"),
    }


def _sleep_stage_timeline(profile: UserProfile, sleep: SleepSession) -> list[dict[str, object]]:
    stages = _timed_stages(sleep)
    if not _covers_sleep(sleep, stages):
        return []
    return [
        {
            "stage": stage,
            "start_time": start,
            "end_time": end,
            "start_clock": _local_clock_time(profile, start),
            "end_clock": _local_clock_time(profile, end),
            "start_minute": _local_minute(profile, start),
            "end_minute": _local_minute(profile, end),
            "offset_start_minutes": round(max(0.0, _minutes_between(sleep.start_time, start)), 1),
            "offset_end_minutes": round(max(0.0, _minutes_between(sleep.start_time, end)), 1),
            "duration_minutes": round(minutes, 1),
        }
        for stage, start, end, minutes in stages
    ]


def _sleep_component_message(key: str, component: dict[str, Any]) -> str | None:
    if key == "duration":
        minutes = number(component, "minutes")
        need = number(component, "core_sleep_need_minutes")
        if minutes is not None and need is not None:
            return f"{_hours_text(minutes)} slept against a {_hours_text(need)} core need."
    if key == "regularity":
        drift = number(component, "average_drift_minutes")
        if drift is not None:
            return f"Average bedtime/wake drift was {round(drift):g} min."
    if key == "continuity":
        efficiency = number(component, "maintenance_efficiency")
        if efficiency is not None:
            return f"Sleep efficiency was {round(efficiency * 100):g}%."
    if key == "timing":
        drift = number(component, "midsleep_alignment_drift_minutes")
        if drift is not None:
            return f"Midsleep alignment drift was {round(drift):g} min."
    if key == "physiology":
        return "Overnight physiology is compared with your baseline."
    if key == "stages":
        rem = number(component, "rem_minutes")
        deep = number(component, "deep_minutes")
        if rem is not None or deep is not None:
            return f"REM {_hours_text(rem or 0)}, deep {_hours_text(deep or 0)}."
    return None


def _sleep_component_detail(key: str, component: dict[str, Any]) -> dict[str, object]:
    return {
        name: value
        for name, value in component.items()
        if name != "score" and isinstance(value, int | float | str)
    }


def _sleep_detail_context(
    period: SleepPeriod,
    latest: DailyScore | None,
    stats: dict[str, object],
    context_sleeps: dict[date, SleepSession],
) -> dict[str, object]:
    physiology = nested(latest.components, "physiology") if latest else {}
    base_need = base_sleep_need_minutes(period.profile)
    context_stats = sleep_period_stats(period.profile, period.targets, context_sleeps)
    return {
        "sleep_target_minutes": period.profile.sleep_target_minutes,
        "adjusted_sleep_need_minutes": period.targets[period.start]
        if period.is_day
        else stats["target_sleep_minutes"],
        "base_sleep_need_minutes": base_need,
        "sleep_debt_minutes": context_stats["sleep_debt_minutes"],
        "sleep_debt_period_days": 7 if period.is_day else period.day_count,
        "target_met_nights": context_stats["target_met_nights"],
        "slept_nights": context_stats["slept_nights"],
        "strain_adjusted_nights": sum(
            sleep.minutes_asleep is not None and period.targets[day] > base_need
            for day, sleep in context_sleeps.items()
        ),
        "hrv_baseline_relation": _physiology_relation(physiology, "hrv"),
        "rhr_baseline_relation": _physiology_relation(physiology, "rhr"),
        "confidence_phase": latest.confidence_phase if latest else None,
        "data_quality": score_quality(latest, "weak" if period.sleeps else "missing"),
    }


def _physiology_relation(physiology: dict[str, Any], key: str) -> str | None:
    signal = nested(physiology, key)
    return baseline_relation(number(signal, "value"), number(signal, "baseline"))


def _sleep_guidance(period: SleepPeriod, latest: DailyScore | None) -> str:
    if not period.sleeps:
        return NO_SLEEP_GUIDANCE
    if not period.is_day:
        return PERIOD_GUIDANCE
    return NIGHT_GUIDANCE[_sleep_band(score_value(latest))]


def _sleep_band(value: float | None) -> str | None:
    return None if value is None else band(value, ((75, "good"), (60, "fair")), "low")


def _hours_text(minutes: float) -> str:
    hours, remainder = divmod(int(round(minutes)), 60)
    return f"{hours}h {remainder:02d}m"


def _sleep_session_payload(profile: UserProfile, sleep: SleepSession) -> dict[str, object]:
    return {
        "id": sleep.id,
        "date": sleep.civil_date,
        "start_time": sleep.start_time,
        "end_time": sleep.end_time,
        **_sleep_clock_times(profile, sleep),
        "duration_minutes": sleep.minutes_asleep,
        "minutes_asleep": sleep.minutes_asleep,
        "time_in_bed_minutes": _time_in_bed_minutes(sleep),
        "minutes_awake": sleep.minutes_awake,
        "sleep_efficiency": _sleep_efficiency(sleep),
        "is_main_sleep": sleep.is_main_sleep,
        "stages_summary": sleep_stages_summary(sleep),
    }


def _sleep_series_point(
    day: date,
    profile: UserProfile,
    sleep: SleepSession | None,
    score: DailyScore | None,
) -> dict[str, object]:
    return {
        "date": day,
        "sleep_session_id": sleep.id if sleep else None,
        **_sleep_clock_times(profile, sleep),
        "duration_minutes": sleep.minutes_asleep if sleep else None,
        "time_in_bed_minutes": _time_in_bed_minutes(sleep) if sleep else None,
        "minutes_awake": sleep.minutes_awake if sleep else None,
        "sleep_efficiency": _sleep_efficiency(sleep) if sleep else None,
        "score": rounded(score_value(score)),
        "score_status": score.status.value if score else None,
        "data_quality": score_quality(score, "weak" if sleep else "missing"),
    }


def _sleep_consistency_payload(score: DailyScore | None) -> dict[str, object] | None:
    regularity = score.components.get("regularity") if score else None
    if not isinstance(regularity, dict):
        return None
    value = number(regularity, "score")
    return {
        "source": "sleep_score.regularity",
        "score": rounded(value),
        "status": "unknown"
        if value is None
        else band(value, ((80, "consistent"), (60, "variable")), "irregular"),
        "details": regularity,
    }


def _sleep_trend_payload(
    current: SleepSession | None,
    previous: SleepSession | None,
    series: list[dict[str, object]],
) -> dict[str, object]:
    def window_average(key: str) -> float | None:
        return rounded(average([point[key] for point in series if point[key] is not None]))

    durations = [sleep.minutes_asleep if sleep else None for sleep in (current, previous)]
    return {
        "duration_change_minutes": None if None in durations else durations[0] - durations[1],
        "window_average_duration_minutes": window_average("duration_minutes"),
        "window_average_efficiency": window_average("sleep_efficiency"),
        "window_average_score": window_average("score"),
    }


def _time_in_bed_minutes(sleep: SleepSession) -> int:
    if sleep.minutes_in_sleep_period is not None:
        return sleep.minutes_in_sleep_period
    return int(_minutes_between(sleep.start_time, sleep.end_time))


def _sleep_efficiency(sleep: SleepSession) -> float | None:
    period = _time_in_bed_minutes(sleep)
    if sleep.minutes_asleep is None or period <= 0:
        return None
    return round(sleep.minutes_asleep / period, 3)


def _timed_stages(sleep: SleepSession) -> list[tuple[str, datetime, datetime, float]]:
    stages = []
    for item in sleep.stages or []:
        stage = item.get("type") or item.get("stage")
        start = _parse_stage_datetime(item.get("startTime"))
        end = _parse_stage_datetime(item.get("endTime"))
        if not stage or start is None or end is None:
            continue
        minutes = _minutes_between(start, end)
        if minutes > 0:
            stages.append((str(stage).upper(), start, end, minutes))
    return stages


def _covers_sleep(
    sleep: SleepSession,
    stages: list[tuple[str, datetime, datetime, float]],
) -> bool:
    covered = sum(minutes for _, _, _, minutes in stages)
    expected = sleep.minutes_in_sleep_period or sleep.minutes_asleep
    if not expected or expected <= 0:
        return covered > 0
    return covered >= expected * 0.65


def _stage_totals(stages: Iterable[tuple[str, float, int]]) -> list[dict[str, object]]:
    totals: dict[str, float] = defaultdict(float)
    counts: dict[str, int] = defaultdict(int)
    for stage, minutes, count in stages:
        totals[stage] += minutes
        counts[stage] += count
    known = [stage for stage in SLEEP_STAGE_ORDER if stage in totals]
    other = sorted(totals.keys() - set(SLEEP_STAGE_ORDER))
    return [
        {"type": stage, "minutes": int(round(totals[stage])), "count": counts[stage]}
        for stage in known + other
    ]


def _parse_stage_datetime(value: object) -> datetime | None:
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value)
    except ValueError:
        return None


def _minutes_between(start: datetime, end: datetime) -> float:
    return (end - start).total_seconds() / 60


def _sleep_clock_times(profile: UserProfile, sleep: SleepSession | None) -> dict[str, str | None]:
    return {
        "bedtime": _local_clock_time(profile, sleep.start_time) if sleep else None,
        "wake_time": _local_clock_time(profile, sleep.end_time) if sleep else None,
    }


def _local_clock_time(profile: UserProfile, value: datetime) -> str:
    if value.tzinfo is None:
        value = value.replace(tzinfo=UTC)
    return value.astimezone(timezone_for_profile(profile)).strftime("%H:%M")


def _local_minute(profile: UserProfile, value: datetime) -> int:
    local = value.astimezone(timezone_for_profile(profile))
    return local.hour * 60 + local.minute
