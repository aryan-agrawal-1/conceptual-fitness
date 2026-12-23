from __future__ import annotations

from datetime import timedelta

from sqlalchemy import case, select

from app.models import DailyBaseline, DailyScore, SleepSession
from app.services.scores import BASELINE_VERSION, SCORE_VERSIONS


BASELINE = DailyBaseline.__table__
SCORE = DailyScore.__table__
SLEEP = SleepSession.__table__
DETAIL_SCORE_FIELDS = ("value", "status", "confidence_phase", "data_quality", "components", "reasons")
SLEEP_COLUMNS = (
    SLEEP.c.id,
    SLEEP.c.start_time,
    SLEEP.c.end_time,
    SLEEP.c.civil_date,
    SLEEP.c.minutes_asleep,
    SLEEP.c.minutes_awake,
    SLEEP.c.minutes_in_sleep_period,
    SLEEP.c.is_main_sleep,
)


def daily_scores(session, user_id, score_type, start, end, fields=DETAIL_SCORE_FIELDS):
    return session.execute(
        select(SCORE.c.score_date, *[SCORE.c[field] for field in fields])
        .where(
            SCORE.c.user_id == user_id,
            SCORE.c.score_type == score_type,
            SCORE.c.algorithm_version == SCORE_VERSIONS[score_type],
            SCORE.c.score_date >= start,
            SCORE.c.score_date <= end,
        )
        .order_by(SCORE.c.score_date)
    ).all()


def sleep_sessions(session, user_id, start, end, stages_from=None):
    stages = (
        [
            case((SLEEP.c.civil_date >= stages_from, column)).label(column.name)
            for column in (SLEEP.c.stages_summary, SLEEP.c.stages)
        ]
        if stages_from is not None
        else []
    )
    return session.execute(
        select(*SLEEP_COLUMNS, *stages)
        .where(
            SLEEP.c.user_id == user_id,
            SLEEP.c.civil_date >= start,
            SLEEP.c.civil_date <= end,
        )
        .order_by(SLEEP.c.start_time)
    ).all()


def score_values_by_type(session, user_id, score_types, start, end):
    values = {score_type: {} for score_type in score_types}
    for score_type, version, day, value in session.execute(
        select(SCORE.c.score_type, SCORE.c.algorithm_version, SCORE.c.score_date, SCORE.c.value).where(
            SCORE.c.user_id == user_id,
            SCORE.c.score_type.in_(score_types),
            SCORE.c.score_date >= start,
            SCORE.c.score_date <= end,
        )
    ):
        if version == SCORE_VERSIONS[score_type]:
            values[score_type][day] = value
    return values


def base_sleep_need_minutes(profile):
    return max(420, min(540, profile.sleep_target_minutes or 480))


def sleep_targets_by_date(session, user_id, profile, strain_values, start, end):
    base = base_sleep_need_minutes(profile)
    baselines = dict(
        session.execute(
            select(BASELINE.c.baseline_date, BASELINE.c.median_value).where(
                BASELINE.c.user_id == user_id,
                BASELINE.c.metric == "strain_load",
                BASELINE.c.algorithm_version == BASELINE_VERSION,
                BASELINE.c.baseline_date >= start,
                BASELINE.c.baseline_date <= end,
            )
        ).all()
    )
    targets = {}
    day = start
    while day <= end:
        load = strain_values.get(day - timedelta(days=1))
        baseline = baselines.get(day)
        raised = load is not None and baseline and load > baseline * 1.5
        targets[day] = min(570, base + 30) if raised else base
        day += timedelta(days=1)
    return targets
