from __future__ import annotations

from datetime import date


def civil(day: date) -> dict[str, object]:
    return {"date": {"year": day.year, "month": day.month, "day": day.day}}


def interval(day: date, start: str, end: str) -> dict[str, object]:
    return {
        "startTime": f"{day}T{start}Z",
        "endTime": f"{day}T{end}Z",
        "civilStartTime": civil(day),
    }


def sample_time(day: date, clock: str) -> dict[str, object]:
    return {"physicalTime": f"{day}T{clock}Z", "civilTime": civil(day)}
