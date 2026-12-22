from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass
from datetime import timedelta
from functools import reduce
from operator import attrgetter
from statistics import mean

from sqlalchemy import Text, and_, cast, func, select

from app.models import (
    DailyScore,
    DailySummary,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
    RawHealthRecord,
    Workout,
)


SCORE = DailyScore.__table__
SUMMARY = DailySummary.__table__
INTERVAL = MetricInterval.__table__
MINUTE_ROLLUP = MetricMinuteRollup.__table__
SAMPLE = MetricSample.__table__
RAW_RECORD = RawHealthRecord.__table__
WORKOUT = Workout.__table__
ONE_MINUTE = timedelta(minutes=1)
SQL_AVERAGE_TOLERANCE = 1e-9
WORKOUT_COLUMNS = (
    WORKOUT.c.id,
    WORKOUT.c.workout_type,
    WORKOUT.c.start_time,
    WORKOUT.c.end_time,
    WORKOUT.c.civil_date,
    WORKOUT.c.duration_seconds,
    WORKOUT.c.title,
    WORKOUT.c.status,
    WORKOUT.c.origin,
    WORKOUT.c.awaiting_wearable,
    WORKOUT.c.raw_summary,
)


@dataclass(frozen=True)
class HeartRateStats:
    average: float | None = None
    minimum: float | None = None
    maximum: float | None = None
    count: int = 0


def completed_workouts(session, user_id, start, end, limit=None):
    return session.execute(
        select(*WORKOUT_COLUMNS)
        .where(
            WORKOUT.c.user_id == user_id,
            WORKOUT.c.civil_date >= start,
            WORKOUT.c.civil_date <= end,
            WORKOUT.c.status == "completed",
            WORKOUT.c.deleted_at.is_(None),
        )
        .order_by(WORKOUT.c.start_time.desc())
        .limit(limit)
    ).all()


def heart_rate_samples_by_workout(session, user_id, workouts):
    samples = heart_rate_rows(
        session, user_id, workouts, MINUTE_ROLLUP, MINUTE_ROLLUP.c.bucket_start, MINUTE_ROLLUP.c.avg_value
    )
    unmatched = [workout for workout in workouts if workout.id not in samples]
    samples.update(
        heart_rate_rows(session, user_id, unmatched, SAMPLE, SAMPLE.c.observed_at, SAMPLE.c.value)
    )
    return samples


def heart_rate_rows(session, user_id, workouts, table, observed_at, value):
    if not workouts:
        return {}
    rows = session.execute(
        select(
            WORKOUT.c.id.label("workout_id"),
            observed_at.label("observed_at"),
            value.label("value"),
            table.c.unit,
            table.c.source_platform,
            table.c.source_device,
        )
        .join(table, heart_rate_during_workouts(user_id, workouts, table, observed_at, value))
        .where(WORKOUT.c.id.in_([workout.id for workout in workouts]))
    ).all()
    samples = defaultdict(list)
    for row in sorted(rows, key=attrgetter("observed_at")):
        samples[row.workout_id].append(row)
    return samples


def heart_rate_during_workouts(user_id, workouts, table, observed_at, value):
    return and_(
        table.c.user_id == user_id,
        table.c.metric == "heart_rate",
        observed_at >= WORKOUT.c.start_time,
        observed_at <= WORKOUT.c.end_time,
        observed_at >= min(workout.start_time for workout in workouts),
        observed_at <= max(workout.end_time for workout in workouts),
        value.is_not(None),
    )


def heart_rate_stats_by_workout(session, user_id, workouts):
    stats = heart_rate_aggregates(
        session, user_id, workouts, MINUTE_ROLLUP, MINUTE_ROLLUP.c.bucket_start, MINUTE_ROLLUP.c.avg_value
    )
    unmatched = [workout for workout in workouts if workout.id not in stats]
    stats.update(
        heart_rate_aggregates(session, user_id, unmatched, SAMPLE, SAMPLE.c.observed_at, SAMPLE.c.value)
    )
    ambiguous = [
        workout for workout in workouts if workout.id in stats and rounding_is_ambiguous(stats[workout.id].average)
    ]
    for workout_id, samples in heart_rate_samples_by_workout(session, user_id, ambiguous).items():
        stats[workout_id] = heart_rate_stats(samples)
    return stats


def heart_rate_aggregates(session, user_id, workouts, table, observed_at, value):
    if not workouts:
        return {}
    aggregates = [func.avg(value), func.min(value), func.max(value), func.count(value)]
    packed_stats = (
        select(reduce(lambda packed, item: packed + " " + item, [cast(item, Text) for item in aggregates]))
        .where(heart_rate_during_workouts(user_id, workouts, table, observed_at, value))
        .correlate(WORKOUT)
        .scalar_subquery()
    )
    rows = session.execute(
        select(WORKOUT.c.id, packed_stats).where(WORKOUT.c.id.in_([workout.id for workout in workouts]))
    ).all()
    stats = {}
    for workout_id, packed in rows:
        if packed is not None:
            average, minimum, maximum, count = packed.split()
            stats[workout_id] = HeartRateStats(float(average), float(minimum), float(maximum), int(count))
    return stats


def heart_rate_stats(samples):
    values = [sample.value for sample in samples]
    if not values:
        return HeartRateStats()
    return HeartRateStats(mean(values), min(values), max(values), len(values))


def rounding_is_ambiguous(value):
    return round(value - SQL_AVERAGE_TOLERANCE, 2) != round(value + SQL_AVERAGE_TOLERANCE, 2)


def zone_intervals_by_workout(session, user_id, workouts):
    if not workouts:
        return {}
    rows = session.execute(
        select(
            WORKOUT.c.id,
            INTERVAL.c.start_time,
            INTERVAL.c.end_time,
            RAW_RECORD.c.raw_json["timeInHeartRateZone"].label("zone"),
        )
        .join(
            INTERVAL,
            and_(
                INTERVAL.c.user_id == user_id,
                INTERVAL.c.metric == "time_in_heart_rate_zone",
                INTERVAL.c.end_time > WORKOUT.c.start_time,
                INTERVAL.c.start_time < WORKOUT.c.end_time,
            ),
        )
        .join(RAW_RECORD, INTERVAL.c.raw_record_id == RAW_RECORD.c.id)
        .where(WORKOUT.c.id.in_([workout.id for workout in workouts]))
    ).all()
    intervals = defaultdict(list)
    for row in rows:
        intervals[row.id].append(row)
    return intervals


def activity_totals_by_workout(session, user_id, workouts, metric):
    totals = minute_totals_by_workout(session, user_id, workouts, metric)
    unmatched = [workout for workout in workouts if workout.id not in totals]
    totals.update(interval_totals_by_workout(session, user_id, unmatched, metric))
    return totals


def minute_totals_by_workout(session, user_id, workouts, metric):
    if not workouts:
        return {}
    rows = session.execute(
        select(
            WORKOUT.c.id,
            WORKOUT.c.start_time,
            WORKOUT.c.end_time,
            MINUTE_ROLLUP.c.bucket_start,
            MINUTE_ROLLUP.c.sum_value,
        )
        .join(
            MINUTE_ROLLUP,
            and_(
                MINUTE_ROLLUP.c.user_id == user_id,
                MINUTE_ROLLUP.c.metric == metric,
                MINUTE_ROLLUP.c.bucket_start < WORKOUT.c.end_time,
                MINUTE_ROLLUP.c.bucket_start >= WORKOUT.c.start_time - ONE_MINUTE,
                MINUTE_ROLLUP.c.bucket_start < max(workout.end_time for workout in workouts),
                MINUTE_ROLLUP.c.bucket_start >= min(workout.start_time for workout in workouts) - ONE_MINUTE,
                MINUTE_ROLLUP.c.sum_value.is_not(None),
            ),
        )
        .where(WORKOUT.c.id.in_([workout.id for workout in workouts]))
    ).all()
    totals = defaultdict(float)
    for workout_id, start, end, bucket_start, value in rows:
        overlap = overlap_seconds(bucket_start, bucket_start + ONE_MINUTE, start, end)
        if overlap > 0:
            totals[workout_id] += value * min(1.0, overlap / 60)
    return {workout_id: total for workout_id, total in totals.items() if total > 0}


def interval_totals_by_workout(session, user_id, workouts, metric):
    if not workouts:
        return {}
    rows = session.execute(
        select(
            WORKOUT.c.id,
            WORKOUT.c.start_time,
            WORKOUT.c.end_time,
            INTERVAL.c.start_time,
            INTERVAL.c.end_time,
            INTERVAL.c.value,
        )
        .join(
            INTERVAL,
            and_(
                INTERVAL.c.user_id == user_id,
                INTERVAL.c.metric == metric,
                INTERVAL.c.end_time > WORKOUT.c.start_time,
                INTERVAL.c.start_time < WORKOUT.c.end_time,
            ),
        )
        .where(WORKOUT.c.id.in_([workout.id for workout in workouts]))
    ).all()
    totals = defaultdict(float)
    for workout_id, start, end, interval_start, interval_end, value in rows:
        overlap = overlap_seconds(interval_start, interval_end, start, end)
        interval_seconds = max(0.0, (interval_end - interval_start).total_seconds())
        if overlap > 0 and interval_seconds > 0:
            totals[workout_id] += value * min(1.0, overlap / interval_seconds)
    return {workout_id: total for workout_id, total in totals.items() if total > 0}


def overlap_seconds(start_a, end_a, start_b, end_b):
    return max(0.0, (min(end_a, end_b) - max(start_a, start_b)).total_seconds())


def strain_loads_by_workout(session, user_id, workouts):
    days = [workout.civil_date for workout in workouts if workout.civil_date is not None]
    if not days:
        return {}
    contributions_by_day = {}
    for day, contributions in session.execute(
        select(SCORE.c.score_date, SCORE.c.components["workout_contributions"]).where(
            SCORE.c.user_id == user_id,
            SCORE.c.score_type == "strain",
            SCORE.c.score_date >= min(days),
            SCORE.c.score_date <= max(days),
        )
    ):
        contributions_by_day.setdefault(day, contributions)
    loads = {}
    for workout in workouts:
        for item in contributions_by_day.get(workout.civil_date) or []:
            if not isinstance(item, dict) or item.get("workout_id") != workout.id:
                continue
            load = item.get("load_points")
            if isinstance(load, int | float):
                loads[workout.id] = round(float(load), 2)
                break
    return loads


def resting_heart_rates_by_date(session, user_id, days):
    if not days:
        return {}
    rates = {
        day: float(value)
        for day, value in session.execute(
            select(SUMMARY.c.summary_date, SUMMARY.c.resting_heart_rate).where(
                SUMMARY.c.user_id == user_id,
                SUMMARY.c.summary_date.in_(days),
                SUMMARY.c.resting_heart_rate.is_not(None),
            )
        )
    }
    missing = days - rates.keys()
    if missing:
        samples = defaultdict(list)
        for day, value in session.execute(
            select(SAMPLE.c.civil_date, SAMPLE.c.value).where(
                SAMPLE.c.user_id == user_id,
                SAMPLE.c.metric == "resting_heart_rate",
                SAMPLE.c.civil_date.in_(missing),
            )
        ):
            samples[day].append(value)
        rates.update({day: mean(values) for day, values in samples.items()})
    return rates
