from __future__ import annotations

from collections import defaultdict
from collections.abc import Collection, Iterable
from datetime import date
from typing import Any

from fastapi import APIRouter, Query

from app.api.deps import CurrentUser, DbSession
from app.api.routes.fitness import _user_workout, _workout_payload
from app.models import UserProfile, Workout
from app.services.detail_payloads import attributes, band, rounded, to_float
from app.services.detail_workouts import (
    HeartRateStats,
    activity_totals_by_workout,
    completed_workouts,
    heart_rate_samples_by_workout,
    heart_rate_stats,
    heart_rate_stats_by_workout,
    overlap_seconds,
    resting_heart_rates_by_date,
    strain_loads_by_workout,
    zone_intervals_by_workout,
)
from app.services.health_dates import estimated_max_heart_rate, get_or_create_profile


router = APIRouter()

WORKOUT_DISTANCE_KEYS = {
    "distanceMeters",
    "distance_meters",
    "distanceInMeters",
    "meters",
}
WORKOUT_DISTANCE_MILLIMETER_KEYS = {
    "distanceMillimeters",
    "distance_millimeters",
    "millimeters",
}
WORKOUT_CALORIE_KEYS = {
    "activeCalories",
    "active_calories",
    "caloriesKcal",
    "calories",
    "kilocalories",
    "kcal",
}
WORKOUT_TOTAL_KEYS = WORKOUT_DISTANCE_KEYS | WORKOUT_DISTANCE_MILLIMETER_KEYS | WORKOUT_CALORIE_KEYS

ZONE_INTENSITIES = {
    "zone_1": "light",
    "zone_2": "moderate",
    "zone_3": "vigorous",
    "zone_4": "peak",
}
RESERVE_ZONE_FLOORS = ((0.85, "zone_4"), (0.70, "zone_3"), (0.60, "zone_2"))
SOURCE_ZONE_MAP = {
    "ZONE_1": "zone_1",
    "1": "zone_1",
    "OUT_OF_RANGE": "zone_1",
    "BELOW_DEFAULT_ZONE_1": "zone_1",
    "LIGHT": "zone_1",
    "ZONE_2": "zone_2",
    "2": "zone_2",
    "FAT_BURN": "zone_2",
    "MODERATE": "zone_2",
    "ZONE_3": "zone_3",
    "3": "zone_3",
    "CARDIO": "zone_3",
    "VIGOROUS": "zone_3",
    "ZONE_4": "zone_4",
    "4": "zone_4",
    "PEAK": "zone_4",
    "MAXIMUM": "zone_4",
}
ZONE_DURATION_KEYS = {
    "lightTime": "LIGHT",
    "moderateTime": "MODERATE",
    "vigorousTime": "VIGOROUS",
    "peakTime": "PEAK",
}


@router.get("/workouts")
def workouts(
    session: DbSession,
    user: CurrentUser,
    start: date = Query(...),
    end: date = Query(...),
) -> list[dict[str, object]]:
    items = completed_workouts(session, user.id, start, end)[::-1]
    profile = get_or_create_profile(session, user.id)
    return workout_summary_payloads(session, profile, items)


@router.get("/workouts/{workout_id}")
def workout_detail(
    session: DbSession,
    user: CurrentUser,
    workout_id: str,
) -> dict[str, object]:
    workout = _user_workout(session, user.id, workout_id)

    profile = get_or_create_profile(session, user.id)
    samples = heart_rate_samples_by_workout(session, user.id, [workout]).get(workout.id, [])
    [payload] = workout_summary_payloads(
        session, profile, [workout], samples_by_workout={workout.id: samples}
    )
    strength_session = _workout_payload(session, workout)
    has_structure = bool(strength_session["exercises"])
    missing_structure = "pending" if workout.awaiting_wearable else "unavailable"
    sources = strength_session["sources"]
    return {
        **payload,
        "heart_rate_samples": [
            attributes(sample, "observed_at", "value", "unit", "source_platform", "source_device")
            for sample in samples
        ],
        "raw_summary": workout.raw_summary,
        "session_structure_status": "available" if has_structure else missing_structure,
        "strength_session": strength_session if has_structure else None,
        "provenance": {
            "original_source": sources[0]["provider"] if sources else workout.origin,
            "current_origin": workout.origin,
            "is_user_edited": workout.is_user_edited,
            "last_edited_at": workout.updated_at if workout.is_user_edited else None,
        },
    }


def workout_summary_payloads(
    session: DbSession,
    profile: UserProfile,
    workouts: list[Workout],
    *,
    samples_by_workout: dict[str, list[Any]] | None = None,
    known_strain_loads: Collection[str] = (),
) -> list[dict[str, object]]:
    if not workouts:
        return []
    user_id = profile.user_id
    zones = _workout_zones(session, profile, workouts, samples_by_workout)
    if samples_by_workout is None:
        stats = heart_rate_stats_by_workout(session, user_id, workouts)
    else:
        stats = {key: heart_rate_stats(samples) for key, samples in samples_by_workout.items()}
    distances = {}
    calories = {}
    for workout in workouts:
        fields = _numeric_fields(workout.raw_summary, WORKOUT_TOTAL_KEYS)
        distances[workout.id] = _workout_distance_from_raw(fields)
        calories[workout.id] = _first_numeric(fields, WORKOUT_CALORIE_KEYS)
    for totals, metric in ((distances, "distance"), (calories, "active_calories")):
        unmatched = [workout for workout in workouts if totals[workout.id] is None]
        totals.update(activity_totals_by_workout(session, user_id, unmatched, metric))
    strain_loads = strain_loads_by_workout(
        session, user_id, [workout for workout in workouts if workout.id not in known_strain_loads]
    )
    payloads = []
    for workout in workouts:
        heart_rate = stats.get(workout.id, HeartRateStats())
        workout_zones, zone_source = zones.get(workout.id) or (_empty_zone_payloads(), "missing")
        payload = {
            "id": workout.id,
            "workout_type": workout.workout_type,
            "start_time": workout.start_time,
            "end_time": workout.end_time,
            "date": workout.civil_date,
            **attributes(
                workout, "duration_seconds", "title", "status", "origin", "awaiting_wearable"
            ),
            "distance_meters": rounded(distances[workout.id]),
            "active_calories": rounded(calories[workout.id]),
            "heart_rate": {
                "average_bpm": rounded(heart_rate.average),
                "min_bpm": rounded(heart_rate.minimum),
                "max_bpm": rounded(heart_rate.maximum),
                "sample_count": heart_rate.count,
            },
            "heart_rate_zones": workout_zones,
            "zone_source": zone_source,
            "intensity": _workout_intensity(workout_zones),
        }
        if workout.id in strain_loads:
            payload["strain_load_points"] = strain_loads[workout.id]
        payloads.append(payload)
    return payloads


def period_zone_payloads(workouts: list[dict[str, Any]]) -> list[dict[str, object]]:
    sources = {workout["zone_source"] for workout in workouts} - {"missing"}
    entries = [
        (zone["zone"], zone["seconds"], zone["source_zones"])
        for workout in workouts
        for zone in workout["heart_rate_zones"]
    ]
    source = "mixed_workouts" if len(sources) > 1 else next(iter(sources), "missing")
    return _zone_payloads(entries, source) or _empty_zone_payloads()


def _workout_zones(
    session: DbSession,
    profile: UserProfile,
    workouts: list[Workout],
    samples_by_workout: dict[str, list[Any]] | None,
) -> dict[str, tuple[list[dict[str, object]], str]]:
    zones = {}

    def add_zones(workout: Workout, entries: list[Any], source: str) -> None:
        payloads = _zone_payloads(entries, source)
        if payloads:
            zones[workout.id] = payloads, source

    for workout in workouts:
        add_zones(workout, _provider_zones(workout.raw_summary), "provider_workout_summary")

    unzoned = [workout for workout in workouts if workout.id not in zones]
    intervals = zone_intervals_by_workout(session, profile.user_id, unzoned)
    for workout in unzoned:
        entries = _interval_zones(workout, intervals.get(workout.id, []))
        add_zones(workout, entries, "time_in_heart_rate_zone")

    unzoned = [workout for workout in unzoned if workout.id not in zones]
    if samples_by_workout is None:
        samples_by_workout = heart_rate_samples_by_workout(session, profile.user_id, unzoned)
    inferable = [workout for workout in unzoned if len(samples_by_workout.get(workout.id, [])) >= 2]
    resting_heart_rates = resting_heart_rates_by_date(
        session,
        profile.user_id,
        {workout.civil_date for workout in inferable if workout.civil_date is not None},
    )
    for workout in inferable:
        inferred_zones = _inferred_zone_payloads(
            profile,
            workout,
            samples_by_workout[workout.id],
            resting_heart_rates.get(workout.civil_date),
        )
        if inferred_zones:
            zones[workout.id] = inferred_zones, "heart_rate_reserve_inferred"
    return zones


def _provider_zones(raw_summary: Any) -> list[tuple[str, float, list[str]]]:
    entries = []
    for index, zone in enumerate(_extract_zone_summaries(raw_summary), start=1):
        seconds = _zone_seconds(zone)
        if seconds is None:
            continue
        source_zone = _source_zone_name(zone) or f"zone_{index}"
        app_zone = _app_zone_from_source(source_zone) or f"zone_{min(index, 4)}"
        entries.append((app_zone, seconds, [source_zone]))
    return entries


def _interval_zones(
    workout: Workout, intervals: list[Any]
) -> list[tuple[str, float, list[str]]]:
    entries = []
    for interval in intervals:
        if not isinstance(interval.zone, dict):
            continue
        source_zone = str(interval.zone.get("heartRateZoneType") or "")
        app_zone = _app_zone_from_source(source_zone)
        overlap = overlap_seconds(
            interval.start_time, interval.end_time, workout.start_time, workout.end_time
        )
        if app_zone is not None and overlap > 0:
            entries.append((app_zone, overlap, [source_zone]))
    return entries


def _inferred_zone_payloads(
    profile: UserProfile,
    workout: Workout,
    samples: list[Any],
    resting_hr: float | None,
) -> list[dict[str, object]]:
    max_hr, max_hr_source = estimated_max_heart_rate(profile, workout.civil_date or date.today())
    if resting_hr is None or max_hr is None or max_hr <= resting_hr:
        return []

    reserve = max_hr - resting_hr
    entries = []
    for current, following in zip(samples, samples[1:]):
        seconds = (following.observed_at - current.observed_at).total_seconds()
        zone = band((current.value - resting_hr) / reserve, RESERVE_ZONE_FLOORS, "zone_1")
        entries.append((zone, min(120.0, max(0.0, seconds)), []))

    payloads = _zone_payloads(entries, "heart_rate_reserve_inferred")
    if not any(payload["seconds"] for payload in payloads):
        return []
    floors = {zone: rounded(resting_hr + reserve * floor) for floor, zone in RESERVE_ZONE_FLOORS}
    return [
        {
            **payload,
            "thresholds": {
                "zone_1": {"min_bpm": None, "max_bpm": floors["zone_2"]},
                "zone_2": {"min_bpm": floors["zone_2"], "max_bpm": floors["zone_3"]},
                "zone_3": {"min_bpm": floors["zone_3"], "max_bpm": floors["zone_4"]},
                "zone_4": {"min_bpm": floors["zone_4"], "max_bpm": None},
            },
            "max_heart_rate": rounded(max_hr),
            "max_heart_rate_source": max_hr_source,
            "resting_heart_rate": rounded(resting_hr),
        }
        for payload in payloads
    ]


def _zone_payloads(
    entries: Iterable[tuple[str, float, list[str]]],
    source: str,
) -> list[dict[str, object]]:
    totals = dict.fromkeys(ZONE_INTENSITIES, 0.0)
    source_zones: dict[str, set[str]] = defaultdict(set)
    for zone, seconds, names in entries:
        totals[zone] += seconds
        source_zones[zone].update(names)
    if not any(totals.values()):
        return []
    return [
        {
            "zone": zone,
            "seconds": int(round(seconds)),
            "minutes": rounded(seconds / 60),
            "source": source,
            "source_zones": sorted(source_zones[zone]),
        }
        for zone, seconds in totals.items()
    ]


def _empty_zone_payloads() -> list[dict[str, object]]:
    return [
        {"zone": zone, "seconds": 0, "minutes": 0.0, "source": "missing", "source_zones": []}
        for zone in ZONE_INTENSITIES
    ]


def _workout_intensity(zones: list[dict[str, Any]]) -> str:
    dominant = max(zones, key=lambda zone: zone["seconds"])
    if sum(zone["seconds"] for zone in zones) == 0:
        return "unknown"
    return ZONE_INTENSITIES[dominant["zone"]]


def _raw_items(payload: Any) -> Iterable[tuple[str | None, Any]]:
    if isinstance(payload, dict):
        return payload.items()
    return [(None, item) for item in payload] if isinstance(payload, list) else []


def _extract_zone_summaries(payload: Any) -> list[dict[str, Any]]:
    if isinstance(payload, dict):
        durations = payload.get("heartRateZoneDurations")
        if isinstance(durations, dict):
            return [
                {"heartRateZoneType": zone, "seconds": durations[key]}
                for key, zone in ZONE_DURATION_KEYS.items()
                if durations.get(key) is not None
            ]
        for key in ("heartRateZones", "heart_rate_zones", "heartRateZoneSummaries", "zones"):
            value = payload.get(key)
            if isinstance(value, list) and all(isinstance(item, dict) for item in value):
                return value
    return [zone for _, value in _raw_items(payload) for zone in _extract_zone_summaries(value)]


def _zone_seconds(zone: dict[str, Any]) -> float | None:
    for key in ("seconds", "durationSeconds"):
        value = zone.get(key)
        seconds = to_float(value.strip().removesuffix("s") if isinstance(value, str) else value)
        if seconds is not None:
            return seconds
    for key in ("minutes", "minute", "durationMinutes"):
        minutes = to_float(zone.get(key))
        if minutes is not None:
            return minutes * 60
    return None


def _source_zone_name(zone: dict[str, Any]) -> str | None:
    names = (zone.get(key) for key in ("heartRateZoneType", "zone", "name", "type"))
    return next((str(name) for name in names if name), None)


def _app_zone_from_source(source_zone: str) -> str | None:
    return SOURCE_ZONE_MAP.get(source_zone.strip().upper().replace(" ", "_").replace("-", "_"))


def _workout_distance_from_raw(fields: list[tuple[str, float]]) -> float | None:
    meters = _first_numeric(fields, WORKOUT_DISTANCE_KEYS)
    if meters is not None:
        return meters
    millimeters = _first_numeric(fields, WORKOUT_DISTANCE_MILLIMETER_KEYS)
    return None if millimeters is None else millimeters / 1000


def _first_numeric(fields: list[tuple[str, float]], keys: set[str]) -> float | None:
    return next((value for key, value in fields if key in keys), None)


def _numeric_fields(payload: Any, keys: set[str]) -> list[tuple[str, float]]:
    fields = []
    for key, value in _raw_items(payload):
        if key in keys and (parsed := to_float(value)) is not None:
            fields.append((key, parsed))
        fields.extend(_numeric_fields(value, keys))
    return fields
