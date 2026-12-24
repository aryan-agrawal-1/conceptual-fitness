from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass, field
from datetime import timedelta

from sqlalchemy import and_, or_, select

from app.models import (
    DailyBaseline,
    DailySummary,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
)
from app.services.interval_totals import interval_totals_by_metric
from app.services.metric_rollups import HIGH_VOLUME_METRICS
from app.services.scores import BASELINE_VERSION


BASELINE = DailyBaseline.__table__
SUMMARY = DailySummary.__table__
DAILY_ROLLUP = MetricDailyRollup.__table__
HOURLY_ROLLUP = MetricHourlyRollup.__table__
INTERVAL = MetricInterval.__table__
MINUTE_ROLLUP = MetricMinuteRollup.__table__
SAMPLE = MetricSample.__table__
SUMMARY_FIELDS = (
    "steps",
    "active_calories",
    "total_calories",
    "distance_meters",
    "resting_heart_rate",
    "heart_rate_variability",
    "oxygen_saturation",
    "respiratory_rate",
    "sleep_minutes",
    "workout_count",
    "data_quality",
    "updated_at",
)


@dataclass
class DailyMetricReads:
    summaries: dict = field(default_factory=dict)
    rollups: dict = field(default_factory=dict)
    samples: dict = field(default_factory=dict)
    interval_totals: dict = field(default_factory=dict)
    baselines: dict = field(default_factory=dict)


def load_daily_metrics(session, user_id, windows):
    if not windows:
        return DailyMetricReads()
    start = min(window[1] for window in windows)
    end = max(window[2] for window in windows)
    summaries = summaries_by_date(session, user_id, start, end)
    rollups = rows_by_metric_and_day(
        session,
        DAILY_ROLLUP,
        DAILY_ROLLUP.c.civil_date,
        ("avg_value", "min_value", "max_value", "sample_count"),
        user_id,
        [
            window
            for window in windows
            if window[0].metric in HIGH_VOLUME_METRICS and not window[0].uses_intervals
        ],
    )
    sample_days = {}
    interval_days = {}
    for config, window_start, window_end in windows:
        covered = {
            day
            for day, summary in summaries.items()
            if config.summary_field and getattr(summary, config.summary_field) is not None
        }
        if not config.uses_intervals:
            covered |= {
                day
                for day, row in rollups.get(config.metric, {}).items()
                if row.avg_value is not None
            }
        uncovered = interval_days if config.uses_intervals else sample_days
        add_uncovered_days(uncovered, config.metric, window_start, window_end, covered)
    return DailyMetricReads(
        summaries=summaries,
        rollups=rollups,
        samples=samples_by_metric(session, user_id, sample_days),
        interval_totals=interval_totals_by_metric(
            session, user_id, uncovered_days_filter(INTERVAL, interval_days)
        )
        if interval_days
        else {},
        baselines=rows_by_metric_and_day(
            session,
            BASELINE,
            BASELINE.c.baseline_date,
            ("median_value", "lower_bound", "upper_bound", "confidence_phase"),
            user_id,
            [window for window in windows if window[0].has_baseline],
            BASELINE.c.algorithm_version == BASELINE_VERSION,
        ),
    )


def add_uncovered_days(uncovered, metric, start, end, covered):
    while start <= end and start in covered:
        start += timedelta(days=1)
    while end >= start and end in covered:
        end -= timedelta(days=1)
    if start <= end:
        uncovered[metric] = (start, end, [day for day in covered if start < day < end])


def uncovered_days_filter(table, uncovered):
    return or_(
        *[
            and_(
                table.c.metric == metric,
                table.c.civil_date >= start,
                table.c.civil_date <= end,
                table.c.civil_date.not_in(covered),
            )
            for metric, (start, end, covered) in uncovered.items()
        ]
    )


def summaries_by_date(session, user_id, start, end):
    rows = session.execute(
        select(SUMMARY.c.summary_date, *[SUMMARY.c[name] for name in SUMMARY_FIELDS]).where(
            SUMMARY.c.user_id == user_id,
            SUMMARY.c.summary_date >= start,
            SUMMARY.c.summary_date <= end,
        )
    ).all()
    return {row.summary_date: row for row in rows}


def rows_by_metric_and_day(session, table, day, fields, user_id, windows, *conditions):
    if not windows:
        return {}
    rows = session.execute(
        select(table.c.metric, day.label("day"), *[table.c[name] for name in fields]).where(
            table.c.user_id == user_id,
            table.c.metric.in_([config.metric for config, _, _ in windows]),
            *conditions,
            day >= min(window[1] for window in windows),
            day <= max(window[2] for window in windows),
        )
    ).all()
    rows_by_metric = defaultdict(dict)
    for row in rows:
        rows_by_metric[row.metric][row.day] = row
    return rows_by_metric


def samples_by_metric(session, user_id, uncovered):
    if not uncovered:
        return {}
    rows = session.execute(
        select(SAMPLE.c.metric, SAMPLE.c.civil_date, SAMPLE.c.value).where(
            SAMPLE.c.user_id == user_id,
            uncovered_days_filter(SAMPLE, uncovered),
        )
    ).all()
    samples = defaultdict(lambda: defaultdict(list))
    for metric, day, value in rows:
        samples[metric][day].append(value)
    return samples


def heart_rate_minutes_query(user_id, start, end):
    return select(
        MINUTE_ROLLUP.c.bucket_start,
        MINUTE_ROLLUP.c.civil_date,
        MINUTE_ROLLUP.c.avg_value,
        MINUTE_ROLLUP.c.unit,
        MINUTE_ROLLUP.c.source_platform,
        MINUTE_ROLLUP.c.source_device,
    ).where(
        MINUTE_ROLLUP.c.user_id == user_id,
        MINUTE_ROLLUP.c.metric == "heart_rate",
        MINUTE_ROLLUP.c.civil_date >= start,
        MINUTE_ROLLUP.c.civil_date <= end,
        MINUTE_ROLLUP.c.avg_value.is_not(None),
    )


def heart_rate_minutes(session, user_id, start, end):
    query = heart_rate_minutes_query(user_id, start, end)
    return session.execute(query.order_by(MINUTE_ROLLUP.c.bucket_start)).all()


def latest_heart_rate_minutes(session, user_id, start, end, limit):
    query = heart_rate_minutes_query(user_id, start, end)
    newest_first = query.order_by(MINUTE_ROLLUP.c.bucket_start.desc()).limit(limit)
    return session.execute(newest_first).all()[::-1]


def activity_hours_by_metric(session, user_id, metrics, day):
    if not metrics:
        return {}
    rows = session.execute(
        select(
            HOURLY_ROLLUP.c.metric,
            HOURLY_ROLLUP.c.bucket_start,
            HOURLY_ROLLUP.c.civil_date,
            HOURLY_ROLLUP.c.sum_value,
            HOURLY_ROLLUP.c.unit,
            HOURLY_ROLLUP.c.source_platform,
            HOURLY_ROLLUP.c.source_device,
        )
        .where(
            HOURLY_ROLLUP.c.user_id == user_id,
            HOURLY_ROLLUP.c.metric.in_(metrics),
            HOURLY_ROLLUP.c.civil_date == day,
            HOURLY_ROLLUP.c.sum_value.is_not(None),
        )
        .order_by(HOURLY_ROLLUP.c.bucket_start)
    ).all()
    hours = defaultdict(list)
    for row in rows:
        hours[row.metric].append(row)
    return hours
