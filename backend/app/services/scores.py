from __future__ import annotations

from dataclasses import dataclass
from datetime import date, timedelta

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app.models import DailyScore, User
from app.services.health_dates import date_range, get_or_create_profile, local_date_for_profile, local_week_start
from app.services.illness import ONE_DAY, IllnessLog
from app.services.readiness_scores import _upsert_readiness_score
from app.services.score_baselines import (
    _detect_timezone_shift_context,
    _upsert_daily_baselines,
)
from app.services.score_data import BASELINE_WINDOW, SCORE_VERSIONS, ScoreData
from app.services.sleep_scores import _upsert_sleep_score
from app.services.strain_scores import _upsert_strain_score, _upsert_strain_target
from app.services.summaries import rebuild_daily_summaries


LOAD_SPAN = timedelta(days=13)


@dataclass(frozen=True)
class ScoreRebuildResult:
    user_id: str
    start: date
    end: date
    scores_rebuilt: int
    baselines_rebuilt: int
    targets_rebuilt: int


def rebuild_derived_scores(
    session: Session,
    *,
    user_id: str,
    start: date,
    end: date,
    include_dependents: bool = False,
) -> ScoreRebuildResult:
    session.execute(select(User.id).where(User.id == user_id).with_for_update())
    profile = get_or_create_profile(session, user_id)
    today = local_date_for_profile(profile)
    if include_dependents:
        latest_score_date = session.scalar(select(func.max(DailyScore.score_date)).where(
            DailyScore.user_id == user_id,
        ))
        today = min(today, max(end, latest_score_date or end))
    effective_end = min(end + timedelta(days=90) if include_dependents else end, today)
    if effective_end < start:
        effective_end = start

    baselines_rebuilt = 0
    session.flush()
    data = ScoreData(session, profile, start)
    day = start
    while day <= effective_end:
        if day > data.loaded_through:
            data.load_through(min(day + LOAD_SPAN, effective_end))
        _detect_timezone_shift_context(data, day)
        baselines_rebuilt += _upsert_daily_baselines(data, day)
        _upsert_sleep_score(data, day)
        previous = data.scores.get((day, "strain"))
        previous_inputs = previous and (previous.value, previous.components, previous.data_quality)
        strain = _upsert_strain_score(data, day)
        strain_inputs = (strain.value, strain.components, strain.data_quality)
        if include_dependents and previous_inputs != strain_inputs:
            effective_end = max(effective_end, min(day + timedelta(days=90), today))
        _upsert_readiness_score(data, day)
        day += timedelta(days=1)

    rebuilt_days = date_range(start, effective_end)
    week_starts = sorted({local_week_start(day) for day in rebuilt_days})
    for week_start in week_starts:
        _upsert_strain_target(data, week_start)
    data.write_results()
    return ScoreRebuildResult(
        user_id=user_id,
        start=start,
        end=effective_end,
        scores_rebuilt=len(SCORE_VERSIONS) * len(rebuilt_days),
        baselines_rebuilt=baselines_rebuilt,
        targets_rebuilt=len(week_starts),
    )


def rebuild_after_health_edit(session: Session, *, user_id: str, days: set[date], include_scores=True) -> None:
    """Publish edited inputs and their dependent scores in the caller's transaction."""
    session.execute(select(User.id).where(User.id == user_id).with_for_update())
    session.flush()
    today = local_date_for_profile(get_or_create_profile(session, user_id))
    dates = sorted(day for day in days if day <= today)
    for day in dates:
        rebuild_daily_summaries(session, user_id=user_id, start=day, end=day)
    if not include_scores:
        return
    rebuilt_through = date.min
    for day in dates:
        if day > rebuilt_through:
            result = rebuild_derived_scores(
                session, user_id=user_id, start=day, end=day, include_dependents=True,
            )
            rebuilt_through = result.end


def rebuild_after_illness_change(
    session: Session,
    *,
    user_id: str,
    before: IllnessLog,
    after: IllnessLog,
) -> bool:
    """Applies or lifts the readiness cap on the days it changed for, and updates today's baselines.

    Other past days keep their scores. Older days are left alone because their baselines may be gone.
    """
    session.flush()
    profile = get_or_create_profile(session, user_id)
    today = local_date_for_profile(profile)
    capped_differently = {
        day for sick_day in before.logged_on.keys() | after.logged_on.keys()
        for day in (sick_day, sick_day + ONE_DAY)
        if before.cap_reason(day) != after.cap_reason(day)
    }
    scored_days = set(session.scalars(select(DailyScore.score_date).where(
        DailyScore.user_id == user_id,
        DailyScore.score_type == "readiness",
        DailyScore.algorithm_version == SCORE_VERSIONS["readiness"],
        DailyScore.score_date.between(today - BASELINE_WINDOW, today),
    )))
    past_days = sorted((capped_differently & scored_days) - {today})
    for day in past_days:
        data = ScoreData(session, profile, day)
        data.load_through(day)
        _upsert_readiness_score(data, day)
        data.write_results()
    rebuilds_today = today in scored_days and (
        today in capped_differently or before.logged_on.keys() != after.logged_on.keys()
    )
    if rebuilds_today:
        rebuild_derived_scores(session, user_id=user_id, start=today, end=today)
    return bool(past_days) or rebuilds_today
