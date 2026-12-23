from __future__ import annotations

from collections import defaultdict
from datetime import date
from typing import Any

from sqlalchemy import case, func, not_, or_, select
from sqlalchemy.orm import Session

from app.models import MetricInterval, RawHealthRecord


FITBIT_PREFERRED_ACTIVITY_METRICS = {"steps", "distance", "active_calories", "total_calories"}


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

    has_platform = or_(
        func.coalesce(MetricInterval.source_platform, "") != "",
        func.coalesce(RawHealthRecord.source_platform, "") != "",
    )
    rows = session.execute(
        select(
            MetricInterval.civil_date,
            MetricInterval.metric,
            MetricInterval.value,
            MetricInterval.source_platform,
            RawHealthRecord.source_platform.label("record_platform"),
            case((not_(has_platform), RawHealthRecord.raw_json)).label("raw_json"),
        )
        .outerjoin(RawHealthRecord, MetricInterval.raw_record_id == RawHealthRecord.id)
        .where(
            MetricInterval.user_id == user_id,
            MetricInterval.metric.in_(metrics),
            MetricInterval.civil_date >= start,
            MetricInterval.civil_date <= end,
        )
    ).all()
    all_totals: dict[date, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    fitbit_totals: dict[date, dict[str, float]] = defaultdict(lambda: defaultdict(float))

    for interval in rows:
        if interval.civil_date is None:
            continue
        all_totals[interval.civil_date][interval.metric] += interval.value
        if (
            interval.metric in FITBIT_PREFERRED_ACTIVITY_METRICS
            and _source_platform(interval) == "FITBIT"
        ):
            fitbit_totals[interval.civil_date][interval.metric] += interval.value

    totals: dict[date, dict[str, float]] = defaultdict(dict)
    for day, metric_totals in all_totals.items():
        for metric, total in metric_totals.items():
            fitbit_total = fitbit_totals.get(day, {}).get(metric)
            totals[day][metric] = fitbit_total if fitbit_total is not None else total
    return totals


def _source_platform(interval: Any) -> str | None:
    if interval.source_platform or interval.record_platform:
        return interval.source_platform or interval.record_platform
    data_source = (interval.raw_json or {}).get("dataSource") or {}
    if not isinstance(data_source, dict):
        return None
    platform = data_source.get("platform")
    return str(platform) if platform is not None else None
