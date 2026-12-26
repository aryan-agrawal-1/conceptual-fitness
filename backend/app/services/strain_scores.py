from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta
from itertools import islice
from math import exp, log
from statistics import mean, median
from typing import Any

from app.core.security import aware, utcnow
from app.models import (
    DailyScore,
    MetricSample,
    ScoreStatus,
    StrainTarget,
    UserProfile,
    Workout,
    WorkoutExercise,
    WorkoutSet,
)
from app.services.detail_payloads import to_float
from app.services.health_dates import date_range, estimated_max_heart_rate, local_date_for_profile
from app.services.metric_rollups import HEART_RATE_MINUTE_RETENTION_DAYS
from app.services.score_data import (
    PRIOR_SET_WINDOW,
    STRAIN_LOAD_VERSION,
    STRAIN_WINDOW,
    ScoreData,
)
from app.services.score_helpers import (
    _clamp,
    _comparable_datetime,
    _days_before,
    _ewma,
    _phase_for_count,
    _reason,
    _save_score,
    _strain_loads,
)


CARDIO_K = {"male": 1.92, "female": 1.67}
CARDIO_K_FALLBACK = 1.795
HRR_ELIGIBILITY_START = 0.30
HRR_FULL_CREDIT = 0.40
MAX_INTERPOLATION_SECONDS = 90
CARDIO_PARTS = ("cardio_load", "source_zone_load", "rpe_load")
ZONE_HRR_MIDPOINTS = {
    "LIGHT": 0.35,
    "MODERATE": 0.50,
    "VIGOROUS": 0.725,
    "PEAK": 0.925,
}
LOCAL_DOSE_THRESHOLD = 5.0
LOCAL_DOSE_SCALE = 10.0
GENERIC_ACTIVE_FRACTION = {
    "upper": 0.35,
    "lower": 0.35,
    "full_body": 0.35,
    "calisthenics": 0.60,
    "circuit": 0.70,
}
GENERIC_POINTS_PER_ACTIVE_MINUTE = {
    "upper": 0.8,
    "lower": 1.0,
    "full_body": 1.1,
    "calisthenics": 0.8,
    "circuit": 0.9,
}
LOWER_BODY = {"quadriceps", "hamstrings", "glutes", "calves", "adductors"}
CIRCUIT_TERMS = ("circuit", "crossfit", "hiit")
STRENGTH_TERMS = ("strength", "weight", "resistance", *CIRCUIT_TERMS)
CARDIO_TERMS = ("run", "walk", "cycle", "bike", "row", "swim", "sport", "cardio", *CIRCUIT_TERMS)
GENERIC_CATEGORY_TERMS = {
    "circuit": CIRCUIT_TERMS,
    "calisthenics": ("calisthen", "bodyweight"),
    "lower": ("lower", "leg"),
    "upper": ("upper",),
}


@dataclass
class LoadTally:
    total: float = 0.0
    workout_total: float = 0.0
    general_total: float = 0.0
    by_workout: dict[str, float] = field(default_factory=dict)

    def add(self, points: float, workout: Workout | None) -> None:
        self.total += points
        if workout is None:
            self.general_total += points
        else:
            self.workout_total += points
            self.by_workout[workout.id] = self.by_workout.get(workout.id, 0.0) + points

    def workouts(self) -> list[dict[str, Any]]:
        return [
            {"workout_id": workout_id, "load_points": round(points, 2)}
            for workout_id, points in self.by_workout.items()
            if round(points, 2) > 0
        ]


def _upsert_strain_score(data: ScoreData, day: date) -> DailyScore:
    profile = data.profile
    samples = data.heart_rates.get(day, [])
    workouts = data.workouts.get(day, [])
    is_today = day == local_date_for_profile(profile)
    if not samples and not workouts and data.summaries.get(day) is None:
        return _save_score(
            data,
            day,
            "strain",
            status=ScoreStatus.in_progress if is_today else ScoreStatus.missing_data,
            reasons=[
                _reason(
                    "waiting_for_activity_data",
                    "info",
                    "Strain load is waiting for heart-rate, workout, or activity data.",
                )
            ],
        )

    max_hr, max_hr_source = _credible_observed_max_hr(
        samples, workouts, *estimated_max_heart_rate(profile, day)
    )
    rhr, rhr_source = _resting_hr_for_strain(data, day, samples)
    movement_minutes = data.movement_minutes.get(day, set())
    cardio = _cardio_load_from_hr(
        samples,
        workouts,
        movement_minutes=movement_minutes,
        rhr=rhr,
        max_hr=max_hr,
        sex=profile.sex,
    )
    covered_minutes = cardio.pop("covered_minute_starts")
    source_zone = _source_zone_load_from_intervals(
        data, day, workouts, covered_minutes, movement_minutes
    ) or _source_zone_load(workouts, cardio["workout_coverage"], sex=profile.sex)
    rpe_fallback = _cardio_rpe_fallback(workouts, cardio["workout_coverage"], source_zone)
    hrr_points, rpe_points = cardio["load_points"], rpe_fallback["load_points"]
    zone_points = source_zone["load_points"] if source_zone else 0.0
    zone_workout_points = source_zone["workout_load_points"] if source_zone else 0.0
    zone_general_points = source_zone["general_activity_load_points"] if source_zone else 0.0
    cardio |= {
        "load_points": round(hrr_points + zone_points + rpe_points, 2),
        "workout_load_points": round(
            cardio["workout_load_points"] + zone_workout_points + rpe_points, 2
        ),
        "general_activity_load_points": round(
            cardio["general_activity_load_points"] + zone_general_points, 2
        ),
        "hrr_load_points": hrr_points,
        "zone_fallback_load_points": zone_points,
        "rpe_fallback_load_points": rpe_points,
    }
    inputs = {
        "max_hr": max_hr,
        "max_hr_source": max_hr_source,
        "resting_hr": rhr,
        "resting_hr_source": rhr_source,
        "hr_sample_count": len(samples),
        "movement_evidence_minutes": len(movement_minutes),
        "cardio_k": _cardio_k(profile.sex),
    }
    if saved := _cardio_saved_before_cleanup(data, day, samples, workouts):
        parts, inputs = saved
        cardio, source_zone, rpe_fallback = (parts[key] for key in CARDIO_PARTS)
    muscular = _muscular_load(data, day, workouts)
    total = round(cardio["load_points"] + muscular["load_points"], 2)
    components = {
        "cardio_load": cardio,
        "source_zone_load": source_zone,
        "muscular_load": muscular,
        "rpe_load": rpe_fallback,
        "total_load": total,
    }
    components["workout_contributions"] = _workout_contributions(components, workouts)
    has_load_evidence = cardio["hr_covered_minutes"] > 0 or source_zone is not None or workouts
    if is_today:
        status = ScoreStatus.in_progress
    else:
        status = ScoreStatus.scored if has_load_evidence else ScoreStatus.missing_data
    return _save_score(
        data,
        day,
        "strain",
        value=None if status == ScoreStatus.missing_data else total,
        status=status,
        confidence_phase=_phase_for_count(len(_strain_loads(data, _days_before(day, 60)))),
        data_quality=_strain_data_quality(cardio, muscular),
        components=components,
        inputs={**inputs, "workout_count": len(workouts)},
        reasons=_strain_reasons(total, components),
    )


def _cardio_saved_before_cleanup(
    data: ScoreData, day: date, samples: list[MetricSample], workouts: list[Workout]
) -> tuple[dict[str, Any], dict[str, Any]] | None:
    """The cardio parts and inputs a day was scored with, once clean-up deleted its heart rate."""
    today = local_date_for_profile(data.profile)
    is_cleaned_up = day < today - timedelta(days=HEART_RATE_MINUTE_RETENTION_DAYS)
    score = data.scores.get((day, "strain"))
    if samples or not is_cleaned_up or score is None:
        return None
    parts = {key: (score.components or {}).get(key) for key in CARDIO_PARTS}
    if not parts["cardio_load"] or not parts["cardio_load"]["hr_covered_minutes"]:
        return None

    workout_ids = {workout.id for workout in workouts}
    removed_points = 0.0
    for key, part in parts.items():
        if part is None:
            continue
        kept = [item for item in part["workouts"] if item["workout_id"] in workout_ids]
        removed_points += sum(
            item["load_points"] for item in part["workouts"] if item["workout_id"] not in workout_ids
        )
        parts[key] = {**part, "workouts": kept}
    cardio = parts["cardio_load"]
    for key in ("load_points", "workout_load_points"):
        cardio[key] = round(max(0.0, cardio[key] - removed_points), 2)
    return parts, score.inputs


def _upsert_strain_target(data: ScoreData, week_start: date) -> StrainTarget:
    week_end = week_start + timedelta(days=6)
    prior_loads = _strain_loads(data, _days_before(week_start, 60))
    current_loads = _strain_loads(data, date_range(week_start, week_end))
    chronic = _chronic_load([load for _, load in prior_loads])
    progress = sum(load for _, load in current_loads)
    target_points = None if chronic is None else round(chronic * 7, 2)
    ratio = round(progress / target_points, 3) if target_points else None
    target = data.strain_targets.get(week_start) or StrainTarget(
        user_id=data.user_id,
        week_start_date=week_start,
        algorithm_version=STRAIN_LOAD_VERSION,
    )
    target.target_load_points = target_points
    target.chronic_load_points = target_points
    target.acute_load_points = round(progress, 2)
    target.progress_load_points = round(progress, 2)
    target.progress_ratio = ratio
    target.load_band = _load_band_for_ratio(ratio)
    target.confidence_phase = _phase_for_count(len(prior_loads))
    target.components = {
        "current_week_loads": [
            {"date": day.isoformat(), "load": load} for day, load in current_loads
        ],
        "prior_valid_days": len(prior_loads),
    }
    target.inputs = {
        "week_start_date": week_start.isoformat(),
        "week_end_date": week_end.isoformat(),
    }
    target.computed_at = utcnow()
    data.session.add(target)
    return target


def _cardio_load_from_hr(
    samples: list[MetricSample],
    workouts: list[Workout],
    *,
    movement_minutes: set[datetime],
    rhr: float | None,
    max_hr: float | None,
    sex: str | None,
) -> dict[str, Any]:
    if len(samples) < 2 or rhr is None or max_hr is None or max_hr <= rhr + 20:
        samples = []
    sorted_samples = sorted(samples, key=lambda item: item.observed_at)
    load = LoadTally()
    eligible_seconds = 0.0
    observed_seconds = 0.0
    long_gap_count = 0
    workout_covered_seconds = {workout.id: 0.0 for workout in workouts}
    covered_minute_starts: set[datetime] = set()
    k = _cardio_k(sex)
    for current, nxt in zip(sorted_samples, sorted_samples[1:]):
        gap = (nxt.observed_at - current.observed_at).total_seconds()
        if gap <= 0:
            continue
        if gap > MAX_INTERPOLATION_SECONDS:
            long_gap_count += 1
            continue
        current_workouts = _workouts_at(current.observed_at, workouts)
        workout = current_workouts[0] if current_workouts else None
        if gap > 75 and workout is None:
            continue
        seconds = min(gap, 60)
        hr = current.value
        if workout is not None:
            seconds = min(seconds, (workout.end_time - current.observed_at).total_seconds())
            if gap > 60:
                hr = mean((current.value, nxt.value))
        if seconds < 30 or hr < 35 or hr > 230:
            continue
        observed_seconds += seconds
        minute_start = current.observed_at.replace(second=0, microsecond=0)
        if workout is None and minute_start not in movement_minutes:
            continue
        intensity = _clamp((hr - rhr) / (max_hr - rhr), 0.0, 1.0)
        load.add(_cardio_dose(intensity, k) * (seconds / 60), workout)
        eligible_seconds += seconds
        covered_minute_starts.add(minute_start)
        for covered_workout in current_workouts:
            remaining = (covered_workout.end_time - current.observed_at).total_seconds()
            workout_covered_seconds[covered_workout.id] += min(gap, 60, remaining)
    hr_covered_minutes = observed_seconds / 60
    workout_seconds = {
        workout.id: (workout.end_time - workout.start_time).total_seconds() for workout in workouts
    }
    total_workout_seconds = sum(max(0.0, seconds) for seconds in workout_seconds.values())
    workout_ratio = (
        min(1.0, sum(workout_covered_seconds.values()) / total_workout_seconds)
        if total_workout_seconds > 0
        else 0.0
    )
    if hr_covered_minutes >= 720 or workout_ratio >= 0.70:
        confidence = "strong"
    elif hr_covered_minutes >= 240 or workout_ratio >= 0.30:
        confidence = "moderate"
    else:
        confidence = "weak"
    return {
        "load_points": round(load.total, 2),
        "workout_load_points": round(load.workout_total, 2),
        "general_activity_load_points": round(load.general_total, 2),
        "covered_minutes": round(eligible_seconds / 60, 1),
        "hr_covered_minutes": round(hr_covered_minutes, 1),
        "long_gap_count": long_gap_count,
        "workout_coverage_ratio": round(workout_ratio, 3),
        "confidence": confidence,
        "workouts": load.workouts(),
        "workout_coverage": {
            workout_id: round(min(1.0, covered / max(1.0, workout_seconds[workout_id])), 3)
            for workout_id, covered in workout_covered_seconds.items()
        },
        "covered_minute_starts": covered_minute_starts,
    }


def _cardio_k(sex: str | None) -> float:
    return CARDIO_K.get((sex or "").lower(), CARDIO_K_FALLBACK)


def _cardio_dose(hrr: float, k: float) -> float:
    if hrr < HRR_ELIGIBILITY_START:
        return 0.0
    eligibility = 1.0
    if hrr < HRR_FULL_CREDIT:
        eligibility = (hrr - HRR_ELIGIBILITY_START) / (HRR_FULL_CREDIT - HRR_ELIGIBILITY_START)
    return 0.64 * hrr * exp(k * hrr) * eligibility


def _resting_hr_for_strain(
    data: ScoreData,
    day: date,
    samples: list[MetricSample],
) -> tuple[float | None, str | None]:
    baseline = data.baselines.get((day, "resting_heart_rate"))
    if baseline is not None and baseline.median_value is not None:
        return baseline.median_value, "baseline"
    summary = data.summaries.get(day)
    if summary and summary.resting_heart_rate:
        return summary.resting_heart_rate, "daily_summary"
    values = sorted(sample.value for sample in samples if 35 <= sample.value <= 230)
    if len(values) < 30:
        return None, None
    low_percentile = values[round((len(values) - 1) * 0.10)]
    return round(_clamp(low_percentile, 40, 90), 1), "observed_low_percentile"


def _muscular_load(data: ScoreData, day: date, workouts: list[Workout]) -> dict[str, Any]:
    contributions = {workout.id: _detailed_muscular_load(data, workout) for workout in workouts}
    counted = [workout for workout in workouts if contributions[workout.id] is not None]
    for workout in workouts:
        if contributions[workout.id] is not None or not _is_strength_workout(workout):
            continue
        uncounted_share = _uncounted_share(workout, counted)
        if uncounted_share > 0:
            contributions[workout.id] = _generic_muscular_load(data, day, workout, uncounted_share)
            counted.append(workout)
    contributing = [item for item in contributions.values() if item is not None]
    detailed = [item for item in contributing if item["source"] == "detailed_sets"]
    if not detailed:
        confidence = "weak"
    elif len(detailed) == len(contributing) and all(
        item["e1rm_coverage"] >= 0.7 for item in detailed
    ):
        confidence = "strong"
    else:
        confidence = "moderate"
    return {
        "load_points": round(sum((item["load_points"] for item in contributing), 0.0), 2),
        "confidence": confidence,
        "workouts": contributing,
    }


def _detailed_muscular_load(data: ScoreData, workout: Workout) -> dict[str, Any] | None:
    exercises = data.exercises.get(workout.id, [])
    local_doses: dict[str, float] = {}
    completed_sets = 0
    baseline_sets = 0
    working_sets = 0
    rir_sets = 0
    exercise_details: list[dict[str, Any]] = []
    for exercise in exercises:
        sets = data.completed_sets.get(exercise.id, [])
        if exercise.measurement_schema == "cardio" or not sets:
            continue
        e1rm, e1rm_source = _exercise_e1rm(data, workout, exercise, sets)
        involvement = _exercise_involvement(
            exercise, data.exercise_mechanics.get(exercise.exercise_id)
        )
        muscle_shares = _muscle_shares(exercise)
        exercise_dose = 0.0
        for item in sets:
            dose = _set_dose(item, exercise, data.profile, e1rm, involvement)
            if dose is None:
                continue
            completed_sets += 1
            baseline_sets += e1rm is not None
            if item.set_type != "warmup":
                working_sets += 1
                rir_sets += item.rir is not None
            exercise_dose += dose
            for muscle, share in muscle_shares.items():
                local_doses[muscle] = local_doses.get(muscle, 0.0) + dose * share
        if exercise_dose > 0:
            exercise_details.append(
                {
                    "exercise_id": exercise.exercise_id,
                    "name": exercise.name_snapshot,
                    "raw_set_dose": round(exercise_dose, 2),
                    "e1rm_kg": round(e1rm, 2) if e1rm is not None else None,
                    "e1rm_source": e1rm_source,
                    "involvement": involvement,
                }
            )
    if completed_sets == 0:
        return None
    local_points = {muscle: _local_muscular_points(dose) for muscle, dose in local_doses.items()}
    rir_coverage = rir_sets / working_sets if working_sets else 0.0
    effort_modifier = 1.0
    if rir_coverage < 0.70 and workout.session_rpe is not None:
        effort_modifier = _session_effort_modifier(workout.session_rpe)
    active_seconds = sum(
        item.duration_seconds or 30
        for exercise in exercises
        for item in data.completed_sets.get(exercise.id, [])
    )
    return {
        "workout_id": workout.id,
        "workout_type": workout.workout_type,
        "load_points": round(sum(local_points.values()) * effort_modifier, 2),
        "source": "detailed_sets",
        "category": _muscular_category(workout, exercises),
        "active_minutes": round(active_seconds / 60, 1),
        "completed_sets": completed_sets,
        "rir_coverage": round(rir_coverage, 3),
        "e1rm_coverage": round(baseline_sets / completed_sets, 3),
        "session_effort_modifier": round(effort_modifier, 3),
        "local_muscle_points": {
            muscle: round(points * effort_modifier, 2) for muscle, points in local_points.items()
        },
        "exercises": exercise_details,
    }


def _set_dose(
    item: WorkoutSet,
    exercise: WorkoutExercise,
    profile: UserProfile,
    e1rm: float | None,
    involvement: float,
) -> float | None:
    load = _effective_load_kg(item, exercise, profile)
    relative_load = _relative_load(load, e1rm)
    if exercise.measurement_schema in {"duration", "duration_load"}:
        if not item.duration_seconds:
            return None
        volume = item.duration_seconds / 30
        relative_load = 1.0 if relative_load is None else relative_load
    elif exercise.measurement_schema == "carry":
        if not item.distance_meters or not load:
            return None
        volume = item.distance_meters / 30
        relative_load = relative_load or 1.0
    else:
        if item.reps is None or item.reps <= 0 or relative_load is None:
            return None
        volume = item.reps
    status_factor = 0.25 if item.set_type == "warmup" else 1.0
    return volume * relative_load * involvement * _set_difficulty(item.rir) * status_factor


def _exercise_e1rm(
    data: ScoreData,
    workout: Workout,
    exercise: WorkoutExercise,
    current_sets: list[WorkoutSet],
) -> tuple[float | None, str]:
    identity = exercise.name_snapshot if exercise.exercise_id is None else exercise.exercise_id
    workout_start = _comparable_datetime(workout.start_time)
    estimates = [
        (estimate, prior_start)
        for item, prior_workout in data.prior_sets.get(identity, [])
        if workout_start - PRIOR_SET_WINDOW
        <= (prior_start := _comparable_datetime(prior_workout.start_time))
        < workout_start
        and (estimate := _set_e1rm(item, exercise, data.profile)) is not None
    ]
    if estimates:
        best, observed_at = max(estimates)
        inactive_days = (workout_start - observed_at).days
        if inactive_days > 42:
            decay_weeks = (inactive_days - 42) / 7
            best *= max(0.90, 1 - 0.005 * decay_weeks)
        return best, "prior_90_day_best"
    provisional = [
        estimate
        for item in current_sets
        if (estimate := _set_e1rm(item, exercise, data.profile)) is not None
    ]
    return (max(provisional), "current_session_provisional") if provisional else (None, "missing")


def _set_e1rm(
    item: WorkoutSet,
    exercise: WorkoutExercise,
    profile: UserProfile,
) -> float | None:
    if item.reps is None or item.reps < 1 or item.reps > 10:
        return None
    load = _effective_load_kg(item, exercise, profile)
    if not load:
        return None
    rir = item.rir if item.rir is not None and 0 <= item.rir <= 3 else 0
    return load * (1 + (item.reps + rir) / 30)


def _effective_load_kg(
    item: WorkoutSet,
    exercise: WorkoutExercise,
    profile: UserProfile,
) -> float | None:
    if item.load_per_implement is not None and item.implement_count:
        load = item.load_per_implement * item.implement_count
    elif item.load_value is not None:
        load = item.load_value
    elif exercise.measurement_schema in {"bodyweight_reps", "assisted_reps"}:
        load = profile.weight_kg
    else:
        load = None
    if load is None:
        return None
    if item.load_unit == "lb":
        load *= 0.45359237
    load += item.added_load_kg or 0.0
    load -= item.assistance_kg or 0.0
    return max(0.0, load)


def _relative_load(load: float | None, e1rm: float | None) -> float | None:
    if load is None or e1rm is None or e1rm <= 0:
        return None
    return _clamp(load / e1rm, 0.0, 1.5)


def _primary_muscles(exercise: WorkoutExercise) -> set[str]:
    return {str(muscle).lower() for muscle in exercise.primary_muscles or []}


def _exercise_involvement(exercise: WorkoutExercise, mechanic: str | None) -> float:
    primary = _primary_muscles(exercise)
    if mechanic == "compound" or len(primary) > 1:
        return 1.2 if primary & LOWER_BODY else 1.0
    return 0.8 if primary & LOWER_BODY else 0.6


def _set_difficulty(rir: float | None) -> float:
    if rir is None or rir <= 3:
        return 1.0
    if rir <= 5:
        return 0.85
    if rir <= 7:
        return 0.70
    return 0.55


def _muscle_shares(exercise: WorkoutExercise) -> dict[str, float]:
    primary = list(dict.fromkeys(exercise.primary_muscles or []))
    secondary = list(dict.fromkeys(exercise.secondary_muscles or []))
    if not primary and not secondary:
        return {exercise.name_snapshot: 1.0}
    primary_total = 0.70 if secondary else 1
    secondary_total = 0.30 if primary else 1
    return {
        **{muscle: primary_total / len(primary) for muscle in primary},
        **{muscle: secondary_total / len(secondary) for muscle in secondary},
    }


def _local_muscular_points(dose: float) -> float:
    if dose <= LOCAL_DOSE_THRESHOLD:
        return dose
    excess = (dose - LOCAL_DOSE_THRESHOLD) / LOCAL_DOSE_SCALE
    return LOCAL_DOSE_THRESHOLD + LOCAL_DOSE_SCALE * log(1 + excess)


def _session_effort_modifier(rpe: float) -> float:
    return _clamp(0.80 + 0.04 * rpe, 0.80, 1.20)


def _generic_muscular_load(
    data: ScoreData, day: date, workout: Workout, uncounted_share: float
) -> dict[str, Any]:
    category = _generic_strength_category(workout)
    rate, source = _personal_category_rate(data, day, category)
    active_minutes = (
        (workout.duration_seconds or 0) / 60 * GENERIC_ACTIVE_FRACTION[category] * uncounted_share
    )
    modifier = _session_effort_modifier(workout.session_rpe or 5.0)
    return {
        "workout_id": workout.id,
        "workout_type": workout.workout_type,
        "load_points": round(rate * active_minutes * modifier, 2),
        "source": source,
        "category": category,
        "active_minutes": round(active_minutes, 1),
        "points_per_active_minute": round(rate, 3),
        "session_effort_modifier": round(modifier, 3),
    }


def _personal_category_rate(data: ScoreData, day: date, category: str) -> tuple[float, str]:
    rates = list(islice(_recent_category_rates(data, day, category), 8))
    if len(rates) >= 3:
        return median(rates), "personal_category_history"
    return GENERIC_POINTS_PER_ACTIVE_MINUTE[category], "generic_category_prior"


def _recent_category_rates(data: ScoreData, day: date, category: str) -> Iterator[float]:
    for score_day in reversed(_days_before(day, STRAIN_WINDOW.days)):
        score = data.scores.get((score_day, "strain"))
        muscular = (score.components or {}).get("muscular_load") if score is not None else None
        for item in (muscular or {}).get("workouts") or []:
            if (
                item.get("source") == "detailed_sets"
                and item.get("category") == category
                and item.get("active_minutes")
            ):
                yield float(item["load_points"]) / float(item["active_minutes"])


def _muscular_category(workout: Workout, exercises: list[WorkoutExercise]) -> str:
    workout_type = (workout.workout_type or "").lower()
    if "circuit" in workout_type or "crossfit" in workout_type:
        return "circuit"
    if any(exercise.measurement_schema == "bodyweight_reps" for exercise in exercises):
        return "calisthenics"
    muscles = set().union(*(_primary_muscles(exercise) for exercise in exercises))
    if muscles and muscles <= LOWER_BODY:
        return "lower"
    return "full_body" if muscles & LOWER_BODY else "upper"


def _workout_mentions(workout: Workout, terms: tuple[str, ...]) -> bool:
    text = " ".join(filter(None, (workout.workout_type, workout.title))).lower()
    return any(term in text for term in terms)


def _generic_strength_category(workout: Workout) -> str:
    for category, terms in GENERIC_CATEGORY_TERMS.items():
        if _workout_mentions(workout, terms):
            return category
    return "full_body"


def _is_strength_workout(workout: Workout) -> bool:
    return _workout_mentions(workout, STRENGTH_TERMS)


def _supports_cardio_rpe_fallback(workout: Workout) -> bool:
    if _is_strength_workout(workout):
        return _workout_mentions(workout, CIRCUIT_TERMS)
    return _workout_mentions(workout, CARDIO_TERMS)


def _source_zone_load(
    workouts: list[Workout],
    workout_coverage: dict[str, float],
    *,
    sex: str | None,
) -> dict[str, Any] | None:
    load = LoadTally()
    zones_seen = 0
    hrr_midpoints = [*ZONE_HRR_MIDPOINTS.values()]
    k = _cardio_k(sex)
    counted: list[Workout] = []
    for workout in workouts:
        uncovered_ratio = _uncounted_share(workout, counted, workout_coverage)
        if uncovered_ratio <= 0:
            continue
        for index, zone in enumerate(_extract_zone_summaries(workout.raw_summary)):
            minutes = _zone_minutes(zone)
            if minutes is None:
                continue
            midpoint = hrr_midpoints[min(index, len(hrr_midpoints) - 1)]
            load.add(minutes * _cardio_dose(midpoint, k) * uncovered_ratio, workout)
            zones_seen += 1
        if load.by_workout.get(workout.id, 0.0) > 0:
            counted.append(workout)
    if zones_seen == 0:
        return None
    return {
        "load_points": round(load.total, 2),
        "zones_seen": zones_seen,
        "source": "provider_zones",
        "workout_load_points": round(load.total, 2),
        "general_activity_load_points": 0.0,
        "workouts": load.workouts(),
    }


def _extract_zone_summaries(payload: Any) -> list[dict[str, Any]]:
    if isinstance(payload, dict):
        for key in ("heartRateZones", "heart_rate_zones", "heartRateZoneSummaries", "zones"):
            value = payload.get(key)
            if isinstance(value, list) and all(isinstance(item, dict) for item in value):
                return value
        payload = list(payload.values())
    if not isinstance(payload, list):
        return []
    return [zone for item in payload for zone in _extract_zone_summaries(item)]


def _zone_minutes(zone: dict[str, Any]) -> float | None:
    for key in ("minutes", "minute", "durationMinutes"):
        value = to_float(zone.get(key))
        if value is not None:
            return value
    seconds = to_float(zone.get("seconds") or zone.get("durationSeconds"))
    return seconds / 60 if seconds is not None else None


def _source_zone_load_from_intervals(
    data: ScoreData,
    day: date,
    workouts: list[Workout],
    covered: set[datetime],
    movement_minutes: set[datetime],
) -> dict[str, Any] | None:
    k = _cardio_k(data.profile.sex)
    load = LoadTally()
    zones_seen = 0
    for interval in data.zone_intervals.get(day, []):
        zone = interval.raw_json.get("timeInHeartRateZone") or {}
        midpoint = ZONE_HRR_MIDPOINTS.get(str(zone.get("heartRateZoneType")))
        interval_seconds = (interval.end_time - interval.start_time).total_seconds()
        if midpoint is None or interval_seconds <= 0:
            continue
        density = min(1.0, max(0.0, interval.value / interval_seconds))
        cursor = interval.start_time.replace(second=0, microsecond=0)
        contributed = False
        while cursor < interval.end_time:
            start = max(cursor, interval.start_time)
            end = min(cursor + timedelta(minutes=1), interval.end_time)
            workout = _workout_for_timestamp(start, workouts)
            if cursor not in covered and (workout is not None or cursor in movement_minutes):
                if workout is not None:
                    end = min(end, workout.end_time)
                minutes = (end - start).total_seconds() / 60
                contribution = minutes * density * _cardio_dose(midpoint, k)
                load.add(contribution, workout)
                contributed = contributed or contribution > 0
                covered.add(cursor)
            cursor += timedelta(minutes=1)
        zones_seen += contributed
    if zones_seen == 0:
        return None
    return {
        "load_points": round(load.total, 2),
        "zones_seen": zones_seen,
        "source": "time_in_heart_rate_zone",
        "workout_load_points": round(load.workout_total, 2),
        "general_activity_load_points": round(load.general_total, 2),
        "workouts": load.workouts(),
    }


def _cardio_rpe_fallback(
    workouts: list[Workout],
    workout_coverage: dict[str, float],
    source_zone: dict[str, Any] | None,
) -> dict[str, Any]:
    zone_workout_ids = {item["workout_id"] for item in (source_zone or {}).get("workouts", [])}
    counted = [workout for workout in workouts if workout.id in zone_workout_ids]
    total = 0.0
    contributing = []
    for workout in workouts:
        if workout.session_rpe is None or workout.id in zone_workout_ids:
            continue
        if not _supports_cardio_rpe_fallback(workout):
            continue
        uncovered_ratio = _uncounted_share(workout, counted, workout_coverage)
        active_minutes = (workout.duration_seconds or 0) / 60 * uncovered_ratio
        contribution = active_minutes * workout.session_rpe / 10
        if contribution <= 0:
            continue
        total += contribution
        counted.append(workout)
        contributing.append(
            {
                "workout_id": workout.id,
                "workout_type": workout.workout_type,
                "active_minutes": round(active_minutes, 1),
                "session_rpe": workout.session_rpe,
                "load_points": round(contribution, 2),
            }
        )
    return {
        "load_points": round(total, 2),
        "source": "session_rpe_uncovered_cardio",
        "workouts": contributing,
    }


def _workout_contributions(
    components: dict[str, Any],
    workouts: list[Workout],
) -> list[dict[str, Any]]:
    points: dict[str, dict[str, float]] = {workout.id: {} for workout in workouts}
    for component_key, contribution_key in (
        ("cardio_load", "cardio"),
        ("source_zone_load", "zones"),
        ("muscular_load", "muscular"),
        ("rpe_load", "rpe"),
    ):
        for item in (components[component_key] or {}).get("workouts", []):
            points[item["workout_id"]][contribution_key] = float(item["load_points"])
    return [
        {
            "workout_id": workout.id,
            "workout_type": workout.workout_type,
            "load_points": round(sum(points[workout.id].values(), 0.0), 2),
            "components": points[workout.id],
        }
        for workout in workouts
    ]


def _credible_observed_max_hr(
    samples: list[MetricSample],
    workouts: list[Workout],
    formula_max: float | None,
    formula_source: str,
) -> tuple[float | None, str]:
    if formula_max is None:
        return formula_max, formula_source
    workout_values = [
        sample.value
        for sample in samples
        if _workout_for_timestamp(sample.observed_at, workouts) is not None
    ]
    candidates = workout_values or [sample.value for sample in samples]
    high_values = sorted((value for value in candidates if 80 <= value <= 230), reverse=True)
    if len(high_values) >= 2:
        observed = mean(high_values[:3])
        if observed >= formula_max + 5:
            return round(observed, 1), "observed_sustained_workout"
    return formula_max, formula_source


def _workouts_at(timestamp: datetime, workouts: list[Workout]) -> list[Workout]:
    return [item for item in workouts if item.start_time <= timestamp < item.end_time]


def _workout_for_timestamp(timestamp: datetime, workouts: list[Workout]) -> Workout | None:
    return next(iter(_workouts_at(timestamp, workouts)), None)


def _uncounted_share(
    workout: Workout, counted: list[Workout], hr_coverage: dict[str, float] | None = None
) -> float:
    """The share of a workout that neither heart rate nor a counted workout covers yet.

    A counted workout only added the part that heart rate had missed, so only that part of the
    time they overlap is taken off here.
    """
    coverage = hr_coverage or {}
    uncovered = max(0.0, 1 - coverage.get(workout.id, 0.0))
    workout_start, workout_end = aware(workout.start_time), aware(workout.end_time)
    duration = (workout_end - workout_start).total_seconds()
    if duration <= 0:
        return uncovered
    counted_seconds = 0.0
    counted_until = workout_start
    for other in sorted(counted, key=lambda item: (aware(item.start_time), aware(item.end_time))):
        start = max(counted_until, aware(other.start_time))
        end = min(workout_end, aware(other.end_time))
        if end > start:
            other_uncovered = max(0.0, 1 - coverage.get(other.id, 0.0))
            counted_seconds += (end - start).total_seconds() * other_uncovered
            counted_until = end
    return max(0.0, uncovered - counted_seconds / duration)


def _chronic_load(loads: list[float]) -> float | None:
    if not loads:
        return None
    return max(mean(loads[-28:]), _ewma(loads, 2 / 29))


def _strain_data_quality(cardio: dict[str, Any], muscular: dict[str, Any]) -> str:
    if muscular["load_points"] <= 0:
        return cardio["confidence"]
    if cardio["load_points"] <= 0:
        return muscular["confidence"]
    return min(
        (cardio["confidence"], muscular["confidence"]),
        key=("weak", "moderate", "strong").index,
    )


def _strain_reasons(total: float, components: dict[str, Any]) -> list[dict[str, Any]]:
    reasons = []
    cardio = components["cardio_load"]["load_points"]
    muscular = components["muscular_load"]["load_points"]
    if total == 0:
        reasons.append(_reason("no_strain_detected", "info", "No meaningful strain was detected."))
    elif cardio >= max(muscular, 1):
        reasons.append(
            _reason(
                "cardio_load_primary",
                "low",
                "Most strain came from cardiovascular load.",
                "neutral",
            )
        )
    if muscular > 0:
        reasons.append(
            _reason(
                "muscular_load_estimated",
                "low",
                "Strength-like activity added muscular load.",
                "neutral",
            )
        )
    return reasons


def _load_band_for_ratio(ratio: float | None) -> str:
    if ratio is None:
        return "unknown"
    if ratio < 0.7:
        return "below"
    if ratio <= 1.15:
        return "steady"
    if ratio <= 1.4:
        return "above"
    return "well_above"
