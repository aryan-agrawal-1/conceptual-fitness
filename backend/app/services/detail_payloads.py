from __future__ import annotations

from calendar import monthrange
from collections import Counter, defaultdict
from dataclasses import dataclass
from datetime import date, timedelta
from itertools import groupby
from statistics import mean

from app.services.health_dates import local_week_start


PERIOD_ADJECTIVES = {"day": "Daily", "week": "Weekly", "month": "Monthly", "year": "Yearly"}
SCORE_FIELDS = (
    "confidence_phase",
    "data_quality",
    "components",
    "inputs",
    "reasons",
    "computed_at",
)
TARGET_FIELDS = (
    "target_load_points",
    "chronic_load_points",
    "acute_load_points",
    "progress_load_points",
    "progress_ratio",
    "load_band",
    "confidence_phase",
    "components",
    "inputs",
    "computed_at",
)


@dataclass(frozen=True)
class Period:
    timeframe: str | None
    start: date
    end: date

    @classmethod
    def containing(cls, day, timeframe):
        return cls(timeframe, *period_window(day, timeframe))

    @property
    def is_day(self):
        return self.timeframe == "day"

    @property
    def days(self):
        return date_range(self.start, self.end)

    @property
    def day_count(self):
        return (self.end - self.start).days + 1

    def heading(self):
        return attributes(self, "timeframe", "start", "end")


def period_window(anchor, timeframe):
    if timeframe == "day":
        return anchor, anchor
    if timeframe == "week":
        start = local_week_start(anchor)
        return start, start + timedelta(days=6)
    if timeframe == "month":
        return anchor.replace(day=1), anchor.replace(day=monthrange(anchor.year, anchor.month)[1])
    return date(anchor.year, 1, 1), date(anchor.year, 12, 31)


def date_range(start, end):
    return [date.fromordinal(day) for day in range(start.toordinal(), end.toordinal() + 1)]


def attributes(item, *names):
    return {name: getattr(item, name) for name in names}


def average(values):
    return mean(values) if values else None


def rounded(value, digits=2):
    return None if value is None else round(float(value), digits)


def to_float(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def number(container, key):
    value = container.get(key) if isinstance(container, dict) else None
    return float(value) if isinstance(value, int | float) else None


def nested(container, *path):
    for key in path:
        container = container.get(key) if isinstance(container, dict) else None
    return container if isinstance(container, dict) else {}


def band(value, floors, lowest):
    return next((label for floor, label in floors if value >= floor), lowest)


def value_counts(values):
    return dict(Counter(value for value in values if value))


def baseline_relation(current, baseline):
    if current is None or baseline is None:
        return None
    if abs(current - baseline) < 0.05:
        return "at_baseline"
    return "above_baseline" if current > baseline else "below_baseline"


def score_payload(score):
    return {
        "value": score.value,
        "unit": score.value_unit,
        "status": score.status.value,
        **attributes(score, *SCORE_FIELDS),
    }


def score_value(score):
    return score.value if score else None


def score_status(score):
    return score.status.value if score else "missing_data"


def score_quality(score, missing="missing"):
    return score.data_quality if score else missing


def scored(scores):
    return [score for score in scores if score.value is not None]


def latest_score(scores):
    return next(reversed(scored(scores) or scores), None)


def scores_by_month(scores):
    return {
        month: list(items)
        for month, items in groupby(scores, key=lambda score: score.score_date.replace(day=1))
    }


def score_coverage(scores, period):
    scored_days = len(scored(scores))
    return {
        "expected_days": period.day_count,
        "scored_days": scored_days,
        "completeness": round(scored_days / period.day_count, 3),
        "quality_counts": value_counts(score.data_quality for score in scores),
        "confidence_counts": value_counts(score.confidence_phase for score in scores),
    }


def status_counts(scores):
    return value_counts(score.status.value for score in scores)


def component_items(score, components, message_for, detail_for):
    items = []
    for key, (label, weight) in components.items():
        component = nested(score.components, key) if score else {}
        value = number(component, "score")
        if value is None:
            continue
        item = {
            "key": key,
            "label": label,
            "score": round(value, 1),
            "weight": weight,
            "message": message_for(key, component),
        }
        detail = detail_for(key, component)
        if detail:
            item["detail"] = detail
        items.append(item)
    return items


def component_averages(scores, components):
    values_by_key = defaultdict(list)
    for score in scored(scores):
        for key in components:
            value = number(nested(score.components, key), "score")
            if value is not None:
                values_by_key[key].append(round(value, 1))
    return [
        {"key": key, "label": components[key][0], "score": round(mean(values), 1)}
        for key, values in values_by_key.items()
    ]
