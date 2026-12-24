from __future__ import annotations

from collections import Counter, defaultdict
from datetime import date
from typing import Any

from fastapi import APIRouter, HTTPException, Query
from sqlalchemy import select
from sqlalchemy.orm import defer

from app.api.deps import CurrentUser, DbSession
from app.api.routes.workouts import workout_summary_payloads
from app.models import DailyScore, StrainTarget, UserProfile, Workout
from app.services.detail_payloads import (
    PERIOD_ADJECTIVES,
    TARGET_FIELDS,
    Period,
    attributes,
    average,
    band,
    baseline_relation,
    component_averages,
    component_items,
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
    scores_by_month,
    status_counts,
)
from app.services.detail_scores import daily_scores as daily_score_rows
from app.services.detail_workouts import completed_workouts
from app.services.health_dates import (
    get_or_create_profile,
    local_date_for_profile,
    local_week_start,
)
from app.services.scores import (
    READINESS_SCORE_VERSION,
    SCORE_VERSIONS,
    STRAIN_LOAD_VERSION,
    rebuild_derived_scores,
)


router = APIRouter(tags=["scores"])
STRAIN_SCORE_FIELDS = ("value", "status", "confidence_phase", "data_quality", "components")
READINESS_COMPONENTS = {
    "sleep_adequacy_debt": ("Sleep recovery", 0.55),
    "autonomic_recovery": ("Autonomic recovery", 0.45),
    "recent_load_fit": ("Recent load recovery", 0.0),
}
DAY_STRAIN_GUIDANCE = (
    "Use today's load alongside your weekly target and readiness "
    "before deciding whether to add more strain."
)
WEEK_STRAIN_GUIDANCE = {
    "below": (
        "You are below your usual weekly load. "
        "Build gradually if recovery and schedule support it."
    ),
    "steady": (
        "You are tracking inside your usual weekly range. "
        "Maintain the plan unless readiness suggests backing off."
    ),
    "above": (
        "This load is above your recent normal. "
        "Add more only if this is an intentional push week."
    ),
    "well_above": (
        "You are well above your usual load. "
        "Prioritize recovery or easy movement unless this spike is planned."
    ),
}
DEFAULT_STRAIN_GUIDANCE = (
    "Keep building enough load for progress without turning every day into a hard day."
)
NO_READINESS_GUIDANCE = (
    "Readiness will appear after sleep and recovery data are available for this period."
)
DAY_READINESS_GUIDANCE = {
    "high": "Recovery signals support a purposeful training day if your plan calls for it.",
    "medium": "Keep the day flexible. You can train, but watch how warm-up effort feels.",
    "low": (
        "Recovery is limited today. "
        "Bias toward easy movement, rest, or reducing planned intensity."
    ),
    None: "Use readiness with recent strain and how you feel before choosing the day.",
}
TREND_READINESS_GUIDANCE = {
    "declining": (
        "Readiness is trending down across this period. "
        "Look for sleep debt, elevated load, or autonomic strain before adding intensity."
    ),
    "improving": (
        "Readiness is improving across this period. "
        "Rebuild load gradually instead of treating one good day as full clearance."
    ),
}
DEFAULT_READINESS_GUIDANCE = (
    "Use the pattern of high and low readiness days "
    "to plan harder sessions around stronger recovery windows."
)


@router.get("/scores/daily")
def daily_scores(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    return _score_payloads(session, user.id, start, end)


@router.post("/scores/rebuild")
def rebuild_scores(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> dict[str, object]:
    result = rebuild_derived_scores(
        session, user_id=user.id, start=start, end=end, include_dependents=True
    )
    session.commit()
    return attributes(
        result,
        "user_id",
        "start",
        "end",
        "scores_rebuilt",
        "baselines_rebuilt",
        "targets_rebuilt",
    )


@router.get("/scores/{score_type}")
def score_history(
    session: DbSession,
    user: CurrentUser,
    score_type: str,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    if score_type not in SCORE_VERSIONS:
        raise HTTPException(status_code=404, detail="Unknown score type")
    return _score_payloads(
        session,
        user.id,
        start,
        end,
        DailyScore.score_type == score_type,
        DailyScore.algorithm_version == SCORE_VERSIONS[score_type],
    )


@router.get("/strain/targets")
def strain_targets(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    return [
        attributes(target, "week_start_date", "algorithm_version", *TARGET_FIELDS)
        for target in _weekly_targets(session, user.id, start, end)
    ]


@router.get("/strain/detail")
def strain_detail(
    session: DbSession,
    user: CurrentUser,
    selected_date: date | None = Query(default=None, alias="date"),
    timeframe: str = Query(default="week", pattern="^(day|week|month|year)$"),
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    period = Period.containing(selected_date or local_date_for_profile(profile), timeframe)
    start, end = period.start, period.end
    scores = daily_score_rows(session, user.id, "strain", start, end, fields=STRAIN_SCORE_FIELDS)
    targets = _weekly_targets(
        session, user.id, start, end, defer(StrainTarget.components), defer(StrainTarget.inputs)
    )
    workouts = completed_workouts(session, user.id, start, end)
    is_long_period = timeframe in {"month", "year"}
    target_bands = Counter(target.load_band for target in targets if target.load_band)
    common_band = target_bands.most_common(1)[0][0] if is_long_period and target_bands else None
    summary = _strain_detail_summary(period, scores, targets)
    summary["load_band"] = common_band or summary["load_band"]
    component_loads = _strain_component_items(scores)

    return {
        **period.heading(),
        "summary": summary,
        "chart": _strain_chart(period, scores, targets),
        "components": {
            "items": component_loads,
            "total_load_points": round(sum(item["load_points"] for item in component_loads), 2),
        },
        "training_context": _strain_training_context(timeframe, scores, targets, target_bands),
        "guidance": {"message": _strain_guidance(timeframe, summary["load_band"], common_band)},
        "contributors": _strain_contributor_payloads(
            session, profile, workouts if is_long_period else workouts[:25], scores
        ),
        "data_quality": _strain_data_quality(scores, period),
    }


@router.get("/readiness/detail")
def readiness_detail(
    session: DbSession,
    user: CurrentUser,
    selected_date: date | None = Query(default=None, alias="date"),
    timeframe: str = Query(default="week", pattern="^(day|week|month|year)$"),
) -> dict[str, object]:
    profile = get_or_create_profile(session, user.id)
    period = Period.containing(selected_date or local_date_for_profile(profile), timeframe)
    scores = daily_score_rows(session, user.id, "readiness", period.start, period.end)
    summary = _readiness_detail_summary(period, scores)

    return {
        **period.heading(),
        "summary": summary,
        "chart": _readiness_chart(period, scores),
        "components": {
            "items": _readiness_component_items(latest_score(scores)),
            "average_items": component_averages(scores, READINESS_COMPONENTS),
        },
        "context": _readiness_context(session, user.id, period, scores),
        "guidance": {"message": _readiness_guidance(timeframe, summary, scores)},
        "reasons": (scores[-1].reasons or []) if scores else [],
        "data_quality": {
            **score_coverage(scores, period),
            "status_counts": status_counts(scores),
        },
    }


def _score_payloads(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
    *conditions: Any,
) -> list[dict[str, object]]:
    scores = session.scalars(
        select(DailyScore)
        .where(
            DailyScore.user_id == user_id,
            *conditions,
            DailyScore.score_date >= start,
            DailyScore.score_date <= end,
        )
        .order_by(DailyScore.score_date, DailyScore.score_type)
    ).all()
    return [
        {
            "date": score.score_date,
            "score_type": score.score_type,
            "algorithm_version": score.algorithm_version,
            **score_payload(score),
        }
        for score in scores
    ]


def _weekly_targets(
    session: DbSession,
    user_id: str,
    start: date,
    end: date,
    *options: Any,
) -> list[StrainTarget]:
    return session.scalars(
        select(StrainTarget)
        .options(*options)
        .where(
            StrainTarget.user_id == user_id,
            StrainTarget.algorithm_version == STRAIN_LOAD_VERSION,
            StrainTarget.week_start_date >= local_week_start(start),
            StrainTarget.week_start_date <= local_week_start(end),
        )
        .order_by(StrainTarget.week_start_date)
    ).all()


def _strain_detail_summary(
    period: Period,
    scores: list[DailyScore],
    targets: list[StrainTarget],
) -> dict[str, object]:
    total = _score_total(scores)
    target = targets[-1] if targets else None
    summary: dict[str, object] = {
        "load_points": round(total, 2),
        **_target_values(target, "target_load_points", "progress_ratio", "load_band"),
        "valid_days": len(scored(scores)),
    }
    if period.is_day:
        score = scores[0] if scores else None
        return {
            **summary,
            "title": "Daily strain load",
            "primary_value": score_value(score),
            "status": score_status(score),
            "data_quality": score_quality(score),
        }
    if period.timeframe == "week":
        return {
            **summary,
            "title": "Weekly load",
            "primary_value": total,
            "progress_load_points": target.progress_load_points if target else total,
            "chronic_load_points": target.chronic_load_points if target else None,
            "acute_load_points": target.acute_load_points if target else total,
        }
    weekly_totals = _weekly_totals(scores)
    average_weekly_load = rounded(average(weekly_totals.values()))
    return {
        **summary,
        "title": "Average weekly load",
        "primary_value": average_weekly_load,
        "average_weekly_load": average_weekly_load,
        "week_count": len(weekly_totals),
        "period_days": period.day_count,
    }


def _target_values(target: StrainTarget | None, *fields: str) -> dict[str, object]:
    return attributes(target, *fields) if target else dict.fromkeys(fields)


def _strain_chart(
    period: Period,
    scores: list[DailyScore],
    targets: list[StrainTarget],
) -> dict[str, object]:
    if period.is_day:
        return {
            "kind": "component_bar",
            "points": _strain_component_items(scores),
        }
    if period.timeframe == "week":
        scores_by_date = {score.score_date: score for score in scores}
        return {
            "kind": "daily_bars",
            **_target_values(
                targets[-1] if targets else None, "target_load_points", "progress_ratio"
            ),
            "points": [_strain_daily_point(day, scores_by_date.get(day)) for day in period.days],
        }
    if period.timeframe == "month":
        targets_by_week = {target.week_start_date: target for target in targets}
        return {
            "kind": "weekly_bars",
            "points": [
                _strain_weekly_point(week_start, load, targets_by_week.get(week_start))
                for week_start, load in _weekly_totals(scores).items()
            ],
        }
    return {
        "kind": "monthly_average_weekly_load",
        "points": [
            {
                "month_start_date": month_start,
                "average_weekly_load": rounded(average(_weekly_totals(month_scores).values())),
                "total_load_points": round(_score_total(month_scores), 2),
            }
            for month_start, month_scores in scores_by_month(scores).items()
        ],
    }


def _strain_daily_point(day: date, score: DailyScore | None) -> dict[str, object]:
    return {
        "date": day,
        "load_points": score_value(score),
        "status": score_status(score),
        "components": {
            item["key"]: item["load_points"]
            for item in _strain_component_items([score] if score else [])
        },
    }


def _strain_weekly_point(
    week_start: date,
    load: float,
    target: StrainTarget | None,
) -> dict[str, object]:
    return {
        "week_start_date": week_start,
        "load_points": round(load, 2),
        **_target_values(target, "target_load_points", "progress_ratio"),
        "load_band": target.load_band if target else "unknown",
    }


def _strain_component_items(scores: list[DailyScore]) -> list[dict[str, object]]:
    workouts = 0.0
    general_activity = 0.0
    for score in scores:
        workout_load, general_load = _user_facing_load_split(score.components)
        workouts += workout_load
        general_activity += general_load
    total = workouts + general_activity
    return [
        {
            "key": key,
            "label": label,
            "load_points": round(load, 2),
            "share": round(round(load, 2) / total, 3),
        }
        for key, label, load in (
            ("workouts", "Workouts", workouts),
            ("general_activity", "General activity", general_activity),
        )
        if round(load, 2)
    ]


def _user_facing_load_split(components: dict[str, Any]) -> tuple[float, float]:
    muscular_load = number(nested(components, "muscular_load"), "load_points") or 0.0
    cardio = nested(components, "cardio_load")
    workout_load = number(cardio, "workout_load_points")
    general_load = number(cardio, "general_activity_load_points")
    if workout_load is None and general_load is None:
        cardio_load = number(cardio, "load_points") or 0.0
        ratio = max(0.0, min(1.0, number(cardio, "workout_coverage_ratio") or 0.0))
        workout_load = cardio_load * ratio
        general_load = cardio_load * (1 - ratio)
    return muscular_load + (workout_load or 0.0), general_load or 0.0


def _workout_contributions(scores: list[DailyScore]) -> dict[str, dict[str, object]]:
    loads: dict[str, float] = defaultdict(float)
    components: dict[str, dict[str, float]] = defaultdict(dict)
    for score in scores:
        for item in (score.components or {}).get("workout_contributions") or []:
            load = number(item, "load_points")
            if load is None or not item.get("workout_id"):
                continue
            workout_id = str(item["workout_id"])
            loads[workout_id] += load
            totals = components[workout_id]
            for key in nested(item, "components"):
                value = number(item["components"], key)
                if value is not None:
                    totals[key] = round(totals.get(key, 0.0) + value, 2)
    return {
        workout_id: {
            "strain_load_points": round(load, 2),
            "strain_components": components[workout_id],
        }
        for workout_id, load in loads.items()
    }


def _strain_contributor_payloads(
    session: DbSession,
    profile: UserProfile,
    workouts: list[Workout],
    scores: list[DailyScore],
) -> list[dict[str, object]]:
    contributions = _workout_contributions(scores)
    payloads = workout_summary_payloads(
        session, profile, workouts, known_strain_loads=contributions.keys()
    )
    return [{**payload, **contributions.get(payload["id"], {})} for payload in payloads]


def _weekly_totals(scores: list[DailyScore]) -> dict[date, float]:
    totals: dict[date, float] = defaultdict(float)
    for score in scored(scores):
        totals[local_week_start(score.score_date)] += score.value
    return totals


def _score_total(scores: list[DailyScore]) -> float:
    return sum(score.value for score in scored(scores))


def _strain_training_context(
    timeframe: str,
    scores: list[DailyScore],
    targets: list[StrainTarget],
    target_bands: Counter,
) -> dict[str, object]:
    latest_target = _target_values(
        targets[-1] if targets else None, "target_load_points", "chronic_load_points", "load_band"
    )
    return {
        "timeframe": timeframe,
        "total_load_points": round(_score_total(scores), 2),
        "average_daily_load": rounded(average([score.value for score in scored(scores)])),
        **{f"latest_{field}": value for field, value in latest_target.items()},
        "target_band_counts": dict(target_bands),
    }


def _strain_guidance(timeframe: str, load_band: str | None, common_band: str | None) -> str:
    if timeframe == "day":
        return DAY_STRAIN_GUIDANCE
    if common_band is not None:
        return (
            f"Most completed weeks were {common_band.replace('_', ' ')}. "
            "Use that pattern to judge consistency, not a single high day."
        )
    return WEEK_STRAIN_GUIDANCE.get(load_band, DEFAULT_STRAIN_GUIDANCE)


def _strain_data_quality(scores: list[DailyScore], period: Period) -> dict[str, object]:
    cardio_loads = [nested(score.components, "cardio_load") for score in scores]
    covered_minutes = sum(number(cardio, "covered_minutes") or 0.0 for cardio in cardio_loads)
    long_gaps = [cardio.get("long_gap_count") for cardio in cardio_loads]
    return {
        **score_coverage(scores, period),
        "heart_rate_covered_minutes": rounded(covered_minutes, 1),
        "long_gap_count": sum(gaps for gaps in long_gaps if isinstance(gaps, int)),
    }


def _readiness_detail_summary(period: Period, scores: list[DailyScore]) -> dict[str, object]:
    latest = scores[-1] if scores else None
    values = [score.value for score in scored(scores)]
    average_score = rounded(average(values), 1)
    summary: dict[str, object] = {
        "title": f"{PERIOD_ADJECTIVES[period.timeframe]} readiness",
        "primary_value": latest.value if period.is_day and latest else average_score,
        "average_score": average_score,
        "latest_score": score_value(latest),
        "status": score_status(latest),
        "readiness_band": _readiness_band(score_value(latest) or average_score),
        "trend": _readiness_trend(period.timeframe, scores),
        "valid_days": len(values),
        "period_days": period.day_count,
        **_extreme_day_counts(values),
    }
    if period.is_day:
        summary["data_quality"] = score_quality(latest)
    return summary


def _extreme_day_counts(values: list[float]) -> dict[str, int]:
    return {
        "low_days": sum(value < 60 for value in values),
        "high_days": sum(value >= 80 for value in values),
    }


def _readiness_chart(period: Period, scores: list[DailyScore]) -> dict[str, object]:
    if period.is_day:
        return {
            "kind": "component_scores",
            "points": _readiness_component_items(latest_score(scores)),
        }
    if period.timeframe == "year":
        months = scores_by_month(scores)
        return {
            "kind": "monthly_average_scores",
            "points": [
                _readiness_month_point(month_start, months.get(month_start, []))
                for month_start in (date(period.start.year, month, 1) for month in range(1, 13))
            ],
        }
    scores_by_date = {score.score_date: score for score in scores}
    return {
        "kind": "daily_line",
        "points": [_readiness_daily_point(day, scores_by_date.get(day)) for day in period.days],
    }


def _readiness_month_point(month: date, scores: list[DailyScore]) -> dict[str, object]:
    values = [score.value for score in scored(scores)]
    return {
        "month_start_date": month,
        "average_score": rounded(average(values), 1),
        **_extreme_day_counts(values),
        "scored_days": len(values),
    }


def _readiness_daily_point(day: date, score: DailyScore | None) -> dict[str, object]:
    return {
        "date": day,
        "score": score_value(score),
        "status": score_status(score),
        "readiness_band": _readiness_band(score_value(score)),
        "data_quality": score_quality(score),
    }


def _readiness_component_items(score: DailyScore | None) -> list[dict[str, object]]:
    return component_items(
        score, READINESS_COMPONENTS, _readiness_component_message, _readiness_component_detail
    )


def _readiness_component_message(key: str, component: dict[str, Any]) -> str | None:
    if key == "sleep_adequacy_debt":
        burden = number(component, "sleep_burden_minutes")
        return None if burden is None else f"Current sleep burden is {round(burden / 60, 1):g}h."
    if key == "autonomic_recovery":
        return "The current night and previous three-night trend are compared with your baseline."
    return (
        "Cardiovascular and muscular load decay across the previous three days "
        "and act as a readiness limiter."
    )


def _readiness_component_detail(key: str, component: dict[str, Any]) -> dict[str, object]:
    if key == "autonomic_recovery":
        return {
            f"{signal}_score": component[signal].get("score")
            for signal in ("hrv", "rhr")
            if isinstance(component.get(signal), dict)
        }
    if key == "recent_load_fit":
        cardio = nested(component, "cardio")
        muscular = nested(component, "muscular")
        return {
            "cardio_score": cardio.get("score"),
            "cardio_residual_exposure": cardio.get("residual_exposure"),
            "muscular_score": muscular.get("score"),
            "muscular_residual_exposure": muscular.get("residual_exposure"),
            "valid_strain_days": component.get("valid_strain_days"),
            "local_readiness_warnings": component.get("local_readiness_warnings") or [],
        }
    return {}


def _readiness_context(
    session: DbSession,
    user_id: str,
    period: Period,
    scores: list[DailyScore],
) -> dict[str, object]:
    valid_scores = scored(scores)
    if not valid_scores:
        valid_scores = session.scalars(
            select(DailyScore)
            .where(
                DailyScore.user_id == user_id,
                DailyScore.score_type == "readiness",
                DailyScore.algorithm_version == READINESS_SCORE_VERSION,
                DailyScore.value.is_not(None),
                DailyScore.score_date <= period.end,
            )
            .order_by(DailyScore.score_date.desc())
            .limit(1)
        ).all()
    latest = latest_score(scores or valid_scores)
    components = latest.components if latest else {}
    anomaly = nested(components, "illness_anomaly_context")
    hrv = _autonomic_context(valid_scores, "hrv")
    rhr = _autonomic_context(valid_scores, "rhr")
    sleep_burden = (
        nested(components, "sleep_adequacy_debt").get("sleep_burden_minutes")
        if period.is_day
        else _average_component(valid_scores, "sleep_adequacy_debt", "sleep_burden_minutes")
    )
    strain_days = _component_numbers(valid_scores, "recent_load_fit", "valid_strain_days")
    return {
        "sleep_burden_minutes": sleep_burden,
        "sleep_debt_minutes": sleep_burden,
        "sleep_debt_minutes_7d": sleep_burden,
        "sleep_debt_period_days": period.day_count,
        "hrv_score": hrv["score"],
        "hrv_baseline_relation": hrv["baseline_relation"],
        "rhr_score": rhr["score"],
        "rhr_baseline_relation": rhr["baseline_relation"],
        "cardio_residual_exposure": _average_component(
            valid_scores, "recent_load_fit", "cardio", "residual_exposure"
        ),
        "muscular_residual_exposure": _average_component(
            valid_scores, "recent_load_fit", "muscular", "residual_exposure"
        ),
        "load_ratio": None,
        "yesterday_load": None,
        "valid_strain_days": int(max(strain_days)) if strain_days else None,
        "anomalies": anomaly.get("anomalies") or [],
        "readiness_cap": anomaly.get("readiness_cap"),
        "confidence_phase": latest.confidence_phase if latest else None,
        "data_quality": score_quality(latest),
    }


def _autonomic_context(scores: list[DailyScore], signal: str) -> dict[str, object]:
    readings = [nested(score.components, "autonomic_recovery", signal) for score in scores]
    compared = [
        (reading["value"], reading["baseline"])
        for reading in readings
        if number(reading, "value") is not None and number(reading, "baseline") is not None
    ]
    signal_scores = _component_numbers(scores, "autonomic_recovery", signal, "score")
    return {
        "score": rounded(average(signal_scores), 1),
        "baseline_relation": baseline_relation(
            average([value for value, _ in compared]),
            average([baseline for _, baseline in compared]),
        ),
    }


def _component_numbers(scores: list[DailyScore], *path: str) -> list[float]:
    *parents, key = path
    values = [number(nested(score.components, *parents), key) for score in scores]
    return [value for value in values if value is not None]


def _average_component(scores: list[DailyScore], *path: str) -> float | None:
    return rounded(average(_component_numbers(scores, *path)), 3)


def _readiness_guidance(
    timeframe: str,
    summary: dict[str, object],
    scores: list[DailyScore],
) -> str:
    if not scores:
        return NO_READINESS_GUIDANCE
    if timeframe == "day":
        return DAY_READINESS_GUIDANCE[summary["readiness_band"]]
    return TREND_READINESS_GUIDANCE.get(summary["trend"], DEFAULT_READINESS_GUIDANCE)


def _readiness_band(value: float | None) -> str | None:
    return None if value is None else band(value, ((85, "high"), (60, "medium")), "low")


def _readiness_trend(timeframe: str, scores: list[DailyScore]) -> str | None:
    if timeframe == "day":
        return None
    values = [score.value for score in scored(scores)]
    if timeframe == "year":
        months = scores_by_month(scored(scores)).values()
        values = [average([score.value for score in month]) for month in months]
    if len(values) < 3:
        return None
    delta = average(values[-3:]) - average(values[:3])
    if delta >= 4:
        return "improving"
    return "declining" if delta <= -4 else "steady"
