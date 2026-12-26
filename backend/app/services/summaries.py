from __future__ import annotations

from collections import Counter, defaultdict
from datetime import date, timedelta
from statistics import median
from typing import Any

from sqlalchemy import and_, or_, select
from sqlalchemy.orm import Session

from app.models import (
    DailySummary,
    MetricDailyRollup,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    User,
    Workout,
)
from app.services.apple_health_mapping import (
    NIGHTLY_WINDOW_METRICS,
)
from app.services.body_metrics import current_body
from app.services.detail_payloads import average, band
from app.services.health_dates import date_range, get_or_create_profile, local_date_for_profile
from app.services.hrv import (
    APPLE_HEALTH_PLATFORM,
    HRV_METRIC,
    RMSSD,
    RMSSD_CALIBRATION_WINDOW_DAYS,
    SDNN,
    hrv_source_approved,
    hrv_value_of_type,
    selected_hrv_type,
)
from app.services.score_helpers import _longest_main_sleep

PREFERRED_SAMPLE_DATA_TYPES: dict[str, str] = {
    HRV_METRIC: "daily-heart-rate-variability",
    "oxygen_saturation": "daily-oxygen-saturation",
    "respiratory_rate": "daily-respiratory-rate",
}
ACTIVITY_METRICS = {"steps", "active_calories", "total_calories", "distance"}
ROLLUP_METRICS = ACTIVITY_METRICS | {"oxygen_saturation"}


def rebuild_daily_summaries(
    session: Session,
    *,
    user_id: str,
    start: date,
    end: date,
) -> list[DailySummary]:
    session.execute(select(User.id).where(User.id == user_id).with_for_update())
    dates = date_range(start, end)
    by_date = _get_or_create_summaries(session, user_id, dates)

    rollups = _rollup_values(session, user_id, start, end)

    samples = session.execute(
        select(
            MetricSample.civil_date,
            MetricSample.metric,
            MetricSample.value,
            MetricSample.measurement_type,
            MetricSample.source_platform,
            MetricSample.raw_record_id,
        ).where(
            MetricSample.user_id == user_id,
            MetricSample.civil_date >= start,
            MetricSample.civil_date <= end,
        )
    ).all()
    preferred_records = _preferred_records(session, user_id, start, end)
    sample_values: dict[tuple[date, str], list[float]] = defaultdict(list)
    preferred_sample_values: dict[tuple[date, str], list[float]] = defaultdict(list)
    for sample in samples:
        if sample.civil_date is None or not _counts_toward_summary(sample):
            continue
        sample_values[sample.civil_date, sample.metric].append(sample.value)
        if (sample.raw_record_id, sample.metric) in preferred_records:
            preferred_sample_values[sample.civil_date, sample.metric].append(sample.value)

    def preferred_average(day: date, metric: str) -> float | None:
        return average(preferred_sample_values.get((day, metric))) or average(
            sample_values.get((day, metric))
        )

    rmssd_nights = _earlier_rmssd_nights(session, user_id, start)

    sleeps = session.execute(
        select(
            SleepSession.id,
            SleepSession.civil_date,
            SleepSession.start_time,
            SleepSession.end_time,
            SleepSession.minutes_asleep,
            SleepSession.is_main_sleep,
        ).where(
            SleepSession.user_id == user_id,
            SleepSession.civil_date >= start,
            SleepSession.civil_date <= end,
        )
    ).all()
    sleep_minutes: dict[date, int] = defaultdict(int)
    sleeps_by_date: dict[date, list[Any]] = defaultdict(list)
    for sleep in sleeps:
        sleeps_by_date[sleep.civil_date].append(sleep)
        if sleep.civil_date and sleep.minutes_asleep:
            sleep_minutes[sleep.civil_date] += sleep.minutes_asleep
    nightly_values = _nightly_values(
        session,
        user_id,
        {_longest_main_sleep(items).id: day for day, items in sleeps_by_date.items()},
    )

    workout_counts = Counter(session.scalars(
        select(Workout.civil_date).where(
            Workout.user_id == user_id,
            Workout.civil_date >= start,
            Workout.civil_date <= end,
            Workout.status == "completed",
            Workout.deleted_at.is_(None),
        )
    ).all())

    for day, summary in by_date.items():
        summary.steps = int(rollups.get(("steps", day)) or 0) or None
        summary.active_calories = rollups.get(("active_calories", day)) or None
        summary.total_calories = rollups.get(("total_calories", day)) or None
        summary.distance_meters = rollups.get(("distance", day)) or None
        summary.resting_heart_rate = average(sample_values.get((day, "resting_heart_rate")))
        summary.hrv_rmssd = preferred_average(day, HRV_METRIC)
        summary.hrv_sdnn = _median(nightly_values.get((day, HRV_METRIC)))
        recent_rmssd_nights = sum(
            1 for night in rmssd_nights if day - timedelta(days=RMSSD_CALIBRATION_WINDOW_DAYS) <= night < day
        )
        summary.heart_rate_variability_type = selected_hrv_type(
            summary.hrv_rmssd, summary.hrv_sdnn, recent_rmssd_nights
        )
        summary.heart_rate_variability = hrv_value_of_type(
            summary, summary.heart_rate_variability_type
        )
        if summary.hrv_rmssd is not None:
            rmssd_nights.append(day)
        summary.oxygen_saturation = (
            preferred_average(day, "oxygen_saturation")
            or rollups.get(("oxygen_saturation", day))
            or average(nightly_values.get((day, "oxygen_saturation")))
        )
        summary.respiratory_rate = preferred_average(day, "respiratory_rate") or average(
            nightly_values.get((day, "respiratory_rate"))
        )
        summary.sleep_minutes = sleep_minutes.get(day) or None
        summary.workout_count = workout_counts[day]
        summary.data_quality = _data_quality(summary)
        session.add(summary)

    _update_profile_body_metrics(session, user_id)
    session.flush()
    return list(by_date.values())


def _get_or_create_summaries(
    session: Session,
    user_id: str,
    dates: list[date],
) -> dict[date, DailySummary]:
    session.flush()
    existing = {
        summary.summary_date: summary
        for summary in session.scalars(
            select(DailySummary).where(
                DailySummary.user_id == user_id,
                DailySummary.summary_date.in_(dates),
            )
        )
    }
    return {
        day: existing.get(day) or DailySummary(user_id=user_id, summary_date=day) for day in dates
    }


def _counts_toward_summary(sample: MetricSample) -> bool:
    if sample.metric in NIGHTLY_WINDOW_METRICS and sample.source_platform == APPLE_HEALTH_PLATFORM:
        return False
    if sample.metric != HRV_METRIC:
        return True
    return sample.measurement_type == RMSSD and hrv_source_approved(sample.source_platform)


def _earlier_rmssd_nights(session: Session, user_id: str, start: date) -> list[date]:
    return list(
        session.scalars(
            select(DailySummary.summary_date).where(
                DailySummary.user_id == user_id,
                DailySummary.summary_date >= start - timedelta(days=RMSSD_CALIBRATION_WINDOW_DAYS),
                DailySummary.summary_date < start,
                DailySummary.hrv_rmssd.is_not(None),
            )
        ).all()
    )


def _nightly_values(
    session: Session,
    user_id: str,
    days_by_sleep: dict[str, date],
) -> dict[tuple[date, str], list[float]]:
    values: dict[tuple[date, str], list[float]] = defaultdict(list)
    if not days_by_sleep:
        return values
    rows = session.execute(
        select(
            SleepSession.id,
            MetricSample.metric,
            MetricSample.value,
            MetricSample.source_platform,
        )
        .join(
            MetricSample,
            and_(
                MetricSample.user_id == user_id,
                MetricSample.observed_at >= SleepSession.start_time,
                MetricSample.observed_at <= SleepSession.end_time,
            ),
        )
        .where(
            SleepSession.id.in_(days_by_sleep),
            or_(
                and_(
                    MetricSample.metric == HRV_METRIC,
                    MetricSample.measurement_type == SDNN,
                    MetricSample.value > 0,
                ),
                and_(
                    MetricSample.metric.in_(NIGHTLY_WINDOW_METRICS),
                    MetricSample.source_platform == APPLE_HEALTH_PLATFORM,
                ),
            ),
        )
    )
    for sleep_id, metric, value, source_platform in rows:
        if metric != HRV_METRIC or hrv_source_approved(source_platform):
            values[days_by_sleep[sleep_id], metric].append(value)
    return values


def _preferred_records(
    session: Session,
    user_id: str,
    start: date,
    end: date,
) -> set[tuple[str, str]]:
    rows = session.execute(
        select(MetricSample.raw_record_id, MetricSample.metric, RawHealthRecord.data_type)
        .join(RawHealthRecord, MetricSample.raw_record_id == RawHealthRecord.id)
        .where(
            MetricSample.user_id == user_id,
            MetricSample.metric.in_(PREFERRED_SAMPLE_DATA_TYPES),
            MetricSample.civil_date >= start,
            MetricSample.civil_date <= end,
            RawHealthRecord.data_type.in_(PREFERRED_SAMPLE_DATA_TYPES.values()),
        )
    )
    return {
        (record_id, metric)
        for record_id, metric, data_type in rows
        if data_type == PREFERRED_SAMPLE_DATA_TYPES[metric]
    }


def _rollup_values(
    session: Session,
    user_id: str,
    start: date,
    end: date,
) -> dict[tuple[str, date], float | None]:
    rows = session.execute(
        select(
            MetricDailyRollup.metric,
            MetricDailyRollup.civil_date,
            MetricDailyRollup.sum_value,
            MetricDailyRollup.avg_value,
        ).where(
            MetricDailyRollup.user_id == user_id,
            MetricDailyRollup.metric.in_(ROLLUP_METRICS),
            MetricDailyRollup.civil_date >= start,
            MetricDailyRollup.civil_date <= end,
        )
    )
    return {
        (metric, day): total if metric in ACTIVITY_METRICS else mean_value
        for metric, day, total, mean_value in rows
    }


def _median(values: list[float] | None) -> float | None:
    return float(median(values)) if values else None


def _data_quality(summary: DailySummary) -> str:
    populated = sum(
        value is not None
        for value in (
            summary.steps,
            summary.active_calories,
            summary.total_calories,
            summary.distance_meters,
            summary.resting_heart_rate,
            summary.heart_rate_variability,
            summary.oxygen_saturation,
            summary.respiratory_rate,
            summary.sleep_minutes,
        )
    )
    return band(populated, ((6, "strong"), (3, "moderate"), (1, "weak")), "missing")


def _update_profile_body_metrics(session: Session, user_id: str) -> None:
    profile = get_or_create_profile(session, user_id)
    body = current_body(session, profile, end=local_date_for_profile(profile))
    profile.weight_kg, profile.height_cm = body.weight_kg, body.height_cm
