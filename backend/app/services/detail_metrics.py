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
    RawHealthRecord,
)
from app.services.interval_totals import FITBIT_PREFERRED_ACTIVITY_METRICS
from app.services.metric_rollups import HIGH_VOLUME_METRICS
from app.services.scores import BASELINE_VERSION


BASELINE = DailyBaseline.__table__
SUMMARY = DailySummary.__table__
DAILY_ROLLUP = MetricDailyRollup.__table__
HOURLY_ROLLUP = MetricHourlyRollup.__table__
INTERVAL = MetricInterval.__table__
MINUTE_ROLLUP = MetricMinuteRollup.__table__
SAMPLE = MetricSample.__table__
RAW_RECORD = RawHealthRecord.__table__
SUMMARY_COLUMNS = (
    SUMMARY.c.summary_date,
    SUMMARY.c.data_quality,
    SUMMARY.c.steps,
    SUMMARY.c.active_calories,
    SUMMARY.c.total_calories,
    SUMMARY.c.distance_meters,
    SUMMARY.c.resting_heart_rate,
    SUMMARY.c.heart_rate_variability,
    SUMMARY.c.oxygen_saturation,
    SUMMARY.c.respiratory_rate,
    SUMMARY.c.sleep_minutes,
    SUMMARY.c.workout_count,
    SUMMARY.c.updated_at,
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
    rollups = rollups_by_metric(session, user_id, windows)
    sample_days = {}
    interval_days = {}
    for config, window_start, window_end in windows:
        summarised = {
            day
            for day, summary in summaries.items()
            if config.summary_field is not None and getattr(summary, config.summary_field) is not None
        }
        if config.sample_metric is not None:
            covered = summarised | {
                day for day, row in rollups.get(config.sample_metric, {}).items() if row.avg_value is not None
            }
            add_uncovered_days(sample_days, config.sample_metric, window_start, window_end, covered)
        if config.interval_metric is not None:
            add_uncovered_days(interval_days, config.interval_metric, window_start, window_end, summarised)
    return DailyMetricReads(
        summaries=summaries,
        rollups=rollups,
        samples=samples_by_metric(session, user_id, sample_days),
        interval_totals=interval_totals_by_metric(session, user_id, interval_days),
        baselines=baselines_by_metric(session, user_id, windows),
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
        select(*SUMMARY_COLUMNS).where(
            SUMMARY.c.user_id == user_id,
            SUMMARY.c.summary_date >= start,
            SUMMARY.c.summary_date <= end,
        )
    ).all()
    return {row.summary_date: row for row in rows}


def rollups_by_metric(session, user_id, windows):
    windows = [window for window in windows if window[0].sample_metric in HIGH_VOLUME_METRICS]
    if not windows:
        return {}
    rows = session.execute(
        select(
            DAILY_ROLLUP.c.metric,
            DAILY_ROLLUP.c.civil_date,
            DAILY_ROLLUP.c.avg_value,
            DAILY_ROLLUP.c.min_value,
            DAILY_ROLLUP.c.max_value,
            DAILY_ROLLUP.c.sample_count,
        ).where(
            DAILY_ROLLUP.c.user_id == user_id,
            DAILY_ROLLUP.c.metric.in_([config.sample_metric for config, _, _ in windows]),
            DAILY_ROLLUP.c.civil_date >= min(window[1] for window in windows),
            DAILY_ROLLUP.c.civil_date <= max(window[2] for window in windows),
        )
    ).all()
    rollups = defaultdict(dict)
    for row in rows:
        rollups[row.metric][row.civil_date] = row
    return rollups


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


def interval_totals_by_metric(session, user_id, uncovered):
    if not uncovered:
        return {}
    rows = session.execute(
        select(
            INTERVAL.c.metric,
            INTERVAL.c.civil_date,
            INTERVAL.c.value,
            INTERVAL.c.source_platform,
            RAW_RECORD.c.source_platform,
            RAW_RECORD.c.raw_json["dataSource"],
        )
        .outerjoin(RAW_RECORD, INTERVAL.c.raw_record_id == RAW_RECORD.c.id)
        .where(
            INTERVAL.c.user_id == user_id,
            uncovered_days_filter(INTERVAL, uncovered),
        )
    ).all()
    all_totals = defaultdict(lambda: defaultdict(float))
    fitbit_totals = defaultdict(lambda: defaultdict(float))
    for metric, day, value, platform, raw_platform, data_source in rows:
        all_totals[metric][day] += value
        platform = platform or raw_platform
        if not platform and isinstance(data_source, dict):
            platform = data_source.get("platform")
        if metric in FITBIT_PREFERRED_ACTIVITY_METRICS and platform == "FITBIT":
            fitbit_totals[metric][day] += value
    return {metric: {**totals, **fitbit_totals[metric]} for metric, totals in all_totals.items()}


def baselines_by_metric(session, user_id, windows):
    windows = [window for window in windows if window[0].baseline_metric is not None]
    if not windows:
        return {}
    rows = session.execute(
        select(
            BASELINE.c.metric,
            BASELINE.c.baseline_date,
            BASELINE.c.median_value,
            BASELINE.c.lower_bound,
            BASELINE.c.upper_bound,
            BASELINE.c.confidence_phase,
        ).where(
            BASELINE.c.user_id == user_id,
            BASELINE.c.metric.in_([config.baseline_metric for config, _, _ in windows]),
            BASELINE.c.algorithm_version == BASELINE_VERSION,
            BASELINE.c.baseline_date >= min(window[1] for window in windows),
            BASELINE.c.baseline_date <= max(window[2] for window in windows),
        )
    ).all()
    baselines = defaultdict(dict)
    for row in rows:
        baselines[row.metric][row.baseline_date] = row
    return baselines


def heart_rate_minutes(session, user_id, start, end):
    return session.execute(
        select(
            MINUTE_ROLLUP.c.bucket_start,
            MINUTE_ROLLUP.c.civil_date,
            MINUTE_ROLLUP.c.avg_value,
            MINUTE_ROLLUP.c.unit,
            MINUTE_ROLLUP.c.source_platform,
            MINUTE_ROLLUP.c.source_device,
        )
        .where(
            MINUTE_ROLLUP.c.user_id == user_id,
            MINUTE_ROLLUP.c.metric == "heart_rate",
            MINUTE_ROLLUP.c.civil_date >= start,
            MINUTE_ROLLUP.c.civil_date <= end,
            MINUTE_ROLLUP.c.avg_value.is_not(None),
        )
        .order_by(MINUTE_ROLLUP.c.bucket_start)
    ).all()


def latest_heart_rate_minutes(session, user_id, start, end, limit):
    rows = session.execute(
        select(
            MINUTE_ROLLUP.c.bucket_start,
            MINUTE_ROLLUP.c.civil_date,
            MINUTE_ROLLUP.c.avg_value,
            MINUTE_ROLLUP.c.unit,
        )
        .where(
            MINUTE_ROLLUP.c.user_id == user_id,
            MINUTE_ROLLUP.c.metric == "heart_rate",
            MINUTE_ROLLUP.c.civil_date >= start,
            MINUTE_ROLLUP.c.civil_date <= end,
            MINUTE_ROLLUP.c.avg_value.is_not(None),
        )
        .order_by(MINUTE_ROLLUP.c.bucket_start.desc())
        .limit(limit)
    ).all()
    return rows[::-1]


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
