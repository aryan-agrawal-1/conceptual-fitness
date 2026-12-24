from __future__ import annotations

from collections import defaultdict
from datetime import date

from sqlalchemy import and_, case, func, select
from sqlalchemy.orm import Session

from app.models import MetricInterval, RawHealthRecord


FITBIT_PREFERRED_ACTIVITY_METRICS = {"steps", "distance", "active_calories", "total_calories"}


def interval_totals_by_metric(session, user_id, condition):
    platform = func.coalesce(
        func.nullif(MetricInterval.source_platform, ""),
        func.nullif(RawHealthRecord.source_platform, ""),
    )
    rows = session.execute(
        select(
            MetricInterval.metric,
            MetricInterval.civil_date,
            MetricInterval.value,
            platform,
            case((platform.is_(None), RawHealthRecord.raw_json["dataSource"])),
        )
        .outerjoin(RawHealthRecord, MetricInterval.raw_record_id == RawHealthRecord.id)
        .where(MetricInterval.user_id == user_id, condition)
    ).all()
    all_totals = defaultdict(lambda: defaultdict(float))
    fitbit_totals = defaultdict(lambda: defaultdict(float))
    for metric, day, value, source_platform, data_source in rows:
        all_totals[metric][day] += value
        if source_platform is None and isinstance(data_source, dict):
            source_platform = data_source.get("platform")
        if metric in FITBIT_PREFERRED_ACTIVITY_METRICS and source_platform == "FITBIT":
            fitbit_totals[metric][day] += value
    return {metric: {**totals, **fitbit_totals[metric]} for metric, totals in all_totals.items()}


def interval_totals_by_date(
    session: Session,
    *,
    user_id: str,
    metrics: set[str],
    start: date,
    end: date,
) -> dict[date, dict[str, float]]:
    if not metrics:
        return {}
    totals_by_metric = interval_totals_by_metric(
        session,
        user_id,
        and_(
            MetricInterval.metric.in_(metrics),
            MetricInterval.civil_date >= start,
            MetricInterval.civil_date <= end,
        ),
    )
    totals: dict[date, dict[str, float]] = defaultdict(dict)
    for metric, days in totals_by_metric.items():
        for day, total in days.items():
            totals[day][metric] = total
    return totals
