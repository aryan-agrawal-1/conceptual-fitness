from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import event, select

from app.db.session import engine
from app.main import app
from app.models import (
    DailyBaseline,
    DailyContext,
    DailyScore,
    DailySummary,
    ExerciseCatalogItem,
    HealthConnection,
    MetricSample,
    RawHealthRecord,
    ScoreStatus,
    SleepSession,
    SyncCursor,
    SyncStatus,
    User,
    UserProfile,
    Workout,
    WorkoutExercise,
    WorkoutSet,
)
from app.services.metric_rollups import HighVolumeRecord, replace_high_volume_rollups
from app.services.normalization import upsert_raw_and_normalized
from app.services.readiness_scores import (
    _anomaly_component,
    _autonomic_component,
    _load_recovery_component,
    _readiness_sleep_component,
)
from app.services.score_baselines import rebuild_daily_baselines
from app.services.score_data import ScoreData
from app.services.scores import (
    BASELINE_VERSION,
    SCORE_VERSIONS,
    rebuild_after_health_edit,
    rebuild_derived_scores,
)
from app.services.sleep_scores import (
    _continuity_score,
    _duration_score,
    _stage_adjusted_sleep_score,
)
from app.services.strain_scores import (
    _cardio_dose,
    _cardio_k,
    _cardio_load_from_hr,
    _exercise_e1rm,
    _movement_minutes,
    _upsert_strain_score,
)


BASELINE_RELATIONS = {"above_baseline", "below_baseline", "at_baseline"}


def _user_with_profile(
    session,
    *,
    birth_year: int = 1992,
    sex: str | None = None,
    weight_kg: float | None = None,
) -> User:
    user = User()
    session.add(user)
    session.flush()
    session.add(
        UserProfile(
            user_id=user.id,
            timezone="UTC",
            birth_year=birth_year,
            sex=sex,
            weight_kg=weight_kg,
            sleep_target_minutes=480,
        )
    )
    session.add(
        HealthConnection(
            user_id=user.id,
            external_user_id=f"health-{user.id}",
            external_legacy_user_id=f"legacy-{user.id}",
            granted_scopes=[],
        )
    )
    session.flush()
    return user


@pytest.fixture
def user(session) -> User:
    return _user_with_profile(session)


def _dt(day: date, hour: int, minute: int = 0) -> datetime:
    return datetime.combine(day, time(hour, minute), tzinfo=UTC)


def _add_sleep(
    session,
    user: User,
    day: date,
    *,
    minutes_asleep: int = 455,
    minutes_awake: int = 35,
    start_hour: int = 22,
    start_minute: int = 30,
) -> None:
    start_day = day - timedelta(days=1) if start_hour >= 12 else day
    start = _dt(start_day, start_hour, start_minute)
    end = start + timedelta(minutes=minutes_asleep + minutes_awake)
    session.add(
        SleepSession(
            user_id=user.id,
            start_time=start,
            end_time=end,
            civil_date=day,
            minutes_asleep=minutes_asleep,
            minutes_awake=minutes_awake,
            minutes_in_sleep_period=minutes_asleep + minutes_awake,
            stages_summary=[
                {"type": "REM", "minutes": 95},
                {"type": "DEEP", "minutes": 70},
            ],
            stages=[],
            is_main_sleep=True,
        )
    )


def _add_summary(
    session,
    user: User,
    day: date,
    *,
    hrv: float = 58,
    rhr: float = 56,
    sleep_minutes: int = 455,
    steps: int = 6500,
    active_calories: float = 320,
    oxygen_saturation: float = 97,
    respiratory_rate: float = 14.5,
) -> None:
    session.add(
        DailySummary(
            user_id=user.id,
            summary_date=day,
            steps=steps,
            active_calories=active_calories,
            total_calories=2300,
            distance_meters=5200,
            resting_heart_rate=rhr,
            heart_rate_variability=hrv,
            heart_rate_variability_type="rmssd",
            hrv_rmssd=hrv,
            oxygen_saturation=oxygen_saturation,
            respiratory_rate=respiratory_rate,
            sleep_minutes=sleep_minutes,
            workout_count=0,
            data_quality="strong",
        )
    )


def _connection(session, user: User) -> HealthConnection:
    return session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))


def _add_sample(session, user: User, metric: str, moment: datetime, value: float, **fields) -> None:
    session.add(
        MetricSample(
            user_id=user.id,
            metric=metric,
            observed_at=moment,
            civil_date=moment.date(),
            value=value,
            **{"unit": "unit", **fields},
        )
    )
    session.flush()


def _add_score(
    session,
    user: User,
    day: date,
    score_type: str,
    value: float,
    components: dict,
) -> None:
    session.add(
        DailyScore(
            user_id=user.id,
            score_date=day,
            score_type=score_type,
            algorithm_version=SCORE_VERSIONS[score_type],
            value=value,
            value_unit="load_points" if score_type == "strain" else "score_0_100",
            status=ScoreStatus.scored,
            confidence_phase="calibrating",
            data_quality="strong",
            components=components,
        )
    )


def _add_exercise(
    session,
    workout: Workout,
    catalog: ExerciseCatalogItem,
    sets: list[dict],
) -> WorkoutExercise:
    exercise = WorkoutExercise(
        workout_id=workout.id,
        exercise_id=catalog.id,
        order_index=0,
        name_snapshot=catalog.name,
        measurement_schema="reps_load",
        primary_muscles=catalog.primary_muscles,
        secondary_muscles=catalog.secondary_muscles,
    )
    session.add(exercise)
    session.flush()
    session.add_all(
        WorkoutSet(
            workout_exercise_id=exercise.id,
            order_index=index,
            status="completed",
            load_unit="kg",
            **fields,
        )
        for index, fields in enumerate(sets)
    )
    return exercise


def _add_workout(
    session,
    user: User,
    start: datetime,
    minutes: int,
    workout_type: str,
    *,
    session_rpe: float | None = None,
) -> Workout:
    workout = Workout(
        user_id=user.id,
        workout_type=workout_type,
        start_time=start,
        end_time=start + timedelta(minutes=minutes),
        civil_date=start.date(),
        duration_seconds=minutes * 60,
        session_rpe=session_rpe,
        raw_summary={},
    )
    session.add(workout)
    session.flush()
    return workout


def _heart_rates(user: User, start: datetime, values: list[float]) -> list[MetricSample]:
    return [
        MetricSample(
            user_id=user.id,
            metric="heart_rate",
            observed_at=start + timedelta(minutes=index),
            civil_date=start.date(),
            value=value,
            unit="bpm",
        )
        for index, value in enumerate(values)
    ]


def _add_hr_workout(session, user: User, day: date, *, bpm: float = 152) -> None:
    start = _dt(day, 7)
    _add_workout(session, user, start, 30, "running")
    session.add_all(_heart_rates(user, start, [bpm] * 31))


def _add_staged_sleep(
    session,
    user: User,
    start: datetime,
    stages: list[tuple[str, int]],
    *,
    minutes_asleep: int,
    minutes_in_sleep_period: int,
) -> None:
    timeline = []
    cursor = start
    for stage, minutes in stages:
        end = cursor + timedelta(minutes=minutes)
        timeline.append(
            {
                "stage": stage,
                "startTime": cursor.isoformat().replace("+00:00", "Z"),
                "endTime": end.isoformat().replace("+00:00", "Z"),
            }
        )
        cursor = end
    summary = [
        {"type": stage, "minutes": str(minutes), "count": "1"} for stage, minutes in stages
    ]
    session.add(
        SleepSession(
            user_id=user.id,
            start_time=start,
            end_time=cursor,
            civil_date=start.date(),
            minutes_asleep=minutes_asleep,
            minutes_awake=dict(stages)["AWAKE"],
            minutes_in_sleep_period=minutes_in_sleep_period,
            stages_summary=summary * 2,
            stages=timeline,
            is_main_sleep=True,
        )
    )
    _add_summary(session, user, start.date(), sleep_minutes=minutes_asleep)


def _loaded(session, user: User, day: date) -> ScoreData:
    session.flush()
    data = ScoreData(session, user.profile, day)
    data.load_through(day)
    return data


def _score(session, user: User, score_type: str, day: date) -> DailyScore:
    return session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == score_type,
            DailyScore.algorithm_version == SCORE_VERSIONS[score_type],
        )
    )


def _rebuild(session, user: User, start: date, end: date) -> None:
    rebuild_derived_scores(session, user_id=user.id, start=start, end=end)
    session.commit()


def _rebuilt_strain(session, user: User, day: date) -> DailyScore:
    _rebuild(session, user, day, day)
    return _score(session, user, "strain", day)


def _rebuilt_baseline(session, user: User, day: date, metric: str) -> DailyBaseline:
    session.flush()
    rebuild_daily_baselines(session, user_id=user.id, profile=user.profile, baseline_date=day)
    return _baseline(session, user.id, day, metric)


def _baseline(session, user_id: str, day: date, metric: str) -> DailyBaseline:
    return session.scalar(
        select(DailyBaseline).where(
            DailyBaseline.user_id == user_id,
            DailyBaseline.baseline_date == day,
            DailyBaseline.metric == metric,
            DailyBaseline.algorithm_version == BASELINE_VERSION,
        )
    )


def _get(user: User, auth_headers, path: str, **params) -> dict:
    response = TestClient(app).get(path, params=params, headers=auth_headers(user))
    assert response.status_code == 200
    return response.json()


def _detail(user: User, auth_headers, kind: str, day: date, timeframe: str = "week") -> dict:
    return _get(
        user, auth_headers, f"/{kind}/detail", date=day.isoformat(), timeframe=timeframe
    )


def _add_baseline(
    session,
    user: User,
    day: date,
    metric: str,
    *,
    centre: float,
    spread: float,
    valid_days: int = 14,
    lower: float | None = None,
    upper: float | None = None,
    metadata: dict | None = None,
) -> None:
    session.add(
        DailyBaseline(
            user_id=user.id,
            baseline_date=day,
            metric=metric,
            algorithm_version=BASELINE_VERSION,
            window_days=28,
            valid_day_count=valid_days,
            mean_value=centre,
            median_value=centre,
            spread_value=spread,
            lower_bound=lower if lower is not None else centre - 2 * spread,
            upper_bound=upper if upper is not None else centre + 2 * spread,
            confidence_phase="calibrating",
            metadata_json=metadata or {},
        )
    )


def test_scores_wait_for_required_sleep(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day, sleep_minutes=0)

    _rebuild(session, user, day, day)

    sleep = _score(session, user, "sleep", day)
    readiness = _score(session, user, "readiness", day)

    assert sleep.value is None
    assert sleep.status.value == "waiting_for_sleep"
    assert readiness.value is None
    assert readiness.status.value == "waiting_for_sleep"


def test_rebuild_scores_materializes_sleep_strain_readiness_and_target(session) -> None:
    user = _user_with_profile(session, birth_year=1990)
    today = datetime.now(UTC).date()
    start = today - timedelta(days=30)
    for offset in range(31):
        day = start + timedelta(days=offset)
        _add_sleep(session, user, day)
        _add_summary(
            session,
            user,
            day,
            hrv=56 + offset % 4,
            rhr=55 + offset % 3,
        )
        _add_hr_workout(session, user, day, bpm=142 + offset % 5 * 3)

    result = rebuild_derived_scores(session, user_id=user.id, start=start, end=today)
    session.commit()

    assert result.scores_rebuilt == 93

    sleep = _score(session, user, "sleep", today)
    strain = _score(session, user, "strain", today)
    readiness = _score(session, user, "readiness", today)

    assert sleep.status.value == "scored"
    assert sleep.confidence_phase == "calibrating"
    assert set(sleep.components) == {
        "duration",
        "regularity",
        "continuity",
        "timing",
        "physiology",
        "stages",
    }
    assert sleep.value and sleep.value >= 80

    assert strain.value and strain.value > 10
    assert strain.value_unit == "load_points"
    assert strain.components["cardio_load"]["workout_coverage_ratio"] >= 0.9
    assert strain.components["cardio_load"]["workout_load_points"] > 0
    assert strain.components["cardio_load"]["general_activity_load_points"] >= 0
    assert strain.components["workout_contributions"][0]["load_points"] > 0
    assert strain.inputs["max_hr_source"] in {"hunt_age_formula", "observed_sustained_workout"}

    assert readiness.status.value == "scored"
    assert readiness.value and readiness.value > 60
    assert readiness.inputs["uses_same_day_strain"] is False
    assert readiness.inputs["algorithm_config"]["base_weights"] == {
        "sleep_adequacy_debt": 0.55,
        "autonomic_recovery": 0.45,
    }
    assert readiness.components["confidence"]["level"] in {"moderate", "high"}


def test_sleep_stage_score_uses_timeline_not_duplicated_summary(session) -> None:
    user = _user_with_profile(session, birth_year=1990)
    day = date.today()
    for offset in range(14, 0, -1):
        _add_staged_sleep(
            session,
            user,
            _dt(day - timedelta(days=offset), 1),
            [("AWAKE", 20), ("LIGHT", 255), ("DEEP", 80), ("REM", 85)],
            minutes_asleep=420,
            minutes_in_sleep_period=440,
        )
    _add_staged_sleep(
        session,
        user,
        _dt(day, 2, 28),
        [("AWAKE", 35), ("LIGHT", 188), ("DEEP", 87), ("REM", 64)],
        minutes_asleep=340,
        minutes_in_sleep_period=375,
    )

    _rebuild(session, user, day, day)

    sleep = _score(session, user, "sleep", day)

    stages_component = sleep.components["stages"]
    assert stages_component["rem_minutes"] == 64
    assert stages_component["deep_minutes"] == 87
    assert stages_component["rem_percent"] == 0.188
    assert stages_component["deep_percent"] == 0.256
    assert stages_component["reference_nights"] == 14
    assert stages_component["timeline_coverage"] == 0.997


def test_sleep_duration_uses_full_shortfall_anchors() -> None:
    assert _duration_score(450, 480)["score"] == 94
    assert _duration_score(390, 480)["score"] == 70
    assert _duration_score(270, 480)["score"] == 20
    assert _duration_score(450, 480)["allowance_minutes"] == 0
    assert _duration_score(600, 480)["unusually_long"] is False
    assert _duration_score(601, 480)["unusually_long"] is True


def test_sleep_stages_are_a_direct_five_percent_component() -> None:
    assert _stage_adjusted_sleep_score(80, {"score": 100}) == 81
    assert _stage_adjusted_sleep_score(80, {"score": 40}) == 78
    assert _stage_adjusted_sleep_score(80, None) == 80


def test_sleep_continuity_uses_waso_and_fragmentation_caps() -> None:
    day = date.today()
    sleep = SleepSession(
        user_id="test-user",
        start_time=_dt(day, 0),
        end_time=_dt(day, 8),
        civil_date=day,
        minutes_asleep=350,
        minutes_awake=130,
        minutes_in_sleep_period=480,
        stages_summary=[],
        stages=[],
        is_main_sleep=True,
    )
    component = _continuity_score(sleep, age=35)
    assert component["score"] == 0
    assert component["severe_fragmentation"] is True


def test_readiness_sleep_recovery_carries_burden_without_double_counting_latest_shortfall(
    session, user
) -> None:
    end = date.today() - timedelta(days=1)
    for offset in range(7, -1, -1):
        day = end - timedelta(days=offset)
        _add_sleep(session, user, day, minutes_asleep=420, minutes_awake=20)
    data = _loaded(session, user, end)

    component = _readiness_sleep_component(data, end, data.sleeps[end][0])

    assert component["duration"]["shortfall_minutes"] == 60
    assert component["sleep_burden_minutes"] == 170.9
    assert component["burden_before_latest_shortfall_minutes"] == 140.9
    assert component["missing_sleep_nights_7d"] == 0
    assert component["score"] == 87.4
    assert component["duration_ceiling"] == 99


def test_readiness_autonomic_recovery_uses_current_and_three_night_deviations(
    session, user
) -> None:
    end = date.today() - timedelta(days=1)
    for offset in range(3, -1, -1):
        day = end - timedelta(days=offset)
        _add_summary(session, user, day, hrv=90.4837, rhr=62)
        _add_baseline(
            session,
            user,
            day,
            "heart_rate_variability",
            centre=100,
            spread=10,
            metadata={
                "transform": "natural_log_rmssd",
                "log_spread": 0.1,
                "hrv_measurement_type": "rmssd",
            },
        )
        _add_baseline(session, user, day, "resting_heart_rate", centre=60, spread=2)

    component = _autonomic_component(_loaded(session, user, end), end)

    assert component["score"] == 65
    assert component["hrv"]["current_z"] == -1
    assert component["hrv"]["recent_valid_nights"] == 3
    assert component["hrv"]["favourable_deviation"] == -1
    assert component["rhr"]["adverse_deviation"] == 1


def test_readiness_load_recovery_weights_the_more_affected_channel(session, user) -> None:
    day = date.today() - timedelta(days=1)
    for offset, (cardio, muscular) in enumerate(((200, 0), (100, 100), (0, 0)), start=1):
        components = {
            "cardio_load": {"load_points": cardio, "confidence": "strong"},
            "muscular_load": {"load_points": muscular, "confidence": "strong", "workouts": []},
        }
        reference_day = day - timedelta(days=offset)
        _add_score(session, user, reference_day, "strain", cardio + muscular, components)
    _add_baseline(session, user, day, "cardio_residual_exposure", centre=100, spread=50)
    _add_baseline(session, user, day, "muscular_residual_exposure", centre=10, spread=10)

    component = _load_recovery_component(_loaded(session, user, day), day)

    assert component["cardio"]["residual_exposure"] == 150
    assert component["cardio"]["score"] == 75
    assert component["muscular"]["residual_exposure"] == 30
    assert component["muscular"]["score"] == 55
    assert component["score"] == 61


def test_readiness_anomaly_modifier_requires_persistence_and_caps_severe_oxygen(
    session, user
) -> None:
    day = date.today() - timedelta(days=1)
    for current, oxygen in ((day - timedelta(days=1), 97), (day, 89)):
        _add_summary(session, user, current, respiratory_rate=17, oxygen_saturation=oxygen)
        _add_baseline(session, user, current, "respiratory_rate", centre=14, spread=1, upper=16)
        _add_baseline(
            session, user, current, "oxygen_saturation", centre=97, spread=1, lower=94, upper=100
        )

    component = _anomaly_component(_loaded(session, user, day), day, {"score": 65})

    assert component["respiratory_group"]["persistent"] is True
    assert component["penalty"] == 10
    assert component["readiness_cap"] == 40
    assert component["cap_reason"] == "severe_oxygen_warning"


def test_personal_baselines_use_metric_specific_calculations(session, user) -> None:
    baseline_day = date(2026, 7, 20)
    workdays = [
        baseline_day - timedelta(days=offset)
        for offset in range(1, 29)
        if (baseline_day - timedelta(days=offset)).weekday() < 5
    ]
    for index, day in enumerate(workdays):
        _add_sleep(
            session,
            user,
            day,
            start_hour=23 if index % 2 == 0 else 0,
            start_minute=50 if index % 2 == 0 else 10,
        )
        _add_summary(
            session,
            user,
            day,
            hrv=25 if index % 2 == 0 else 100,
            rhr=55 + index % 3,
        )

    start = _rebuilt_baseline(session, user, baseline_day, "sleep_start_minute")
    assert min(start.median_value, 1440 - start.median_value) <= 10
    assert start.metadata_json["method"] == "day_type_circular_median_mad"
    assert start.metadata_json["day_type"] == "workday"

    hrv = _baseline(session, user.id, baseline_day, "heart_rate_variability")
    assert hrv.metadata_json["transform"] == "natural_log_rmssd"
    assert round(hrv.median_value, 4) == 50
    assert hrv.metadata_json["recent_trend"]["valid_readings"] == 7


def test_oxygen_baseline_uses_lower_tail_not_symmetric_bounds(session, user) -> None:
    baseline_day = date(2026, 7, 20)
    for offset, value in enumerate([90.0, 96.0, 97.0, 98.0, 99.0], start=1):
        _add_summary(session, user, baseline_day - timedelta(days=offset), oxygen_saturation=value)

    baseline = _rebuilt_baseline(session, user, baseline_day, "oxygen_saturation")

    assert baseline.median_value == 97
    assert baseline.lower_bound == 92.4
    assert baseline.upper_bound == 100
    assert baseline.metadata_json["one_sided"] == "lower"


def test_strain_uses_observed_resting_hr_when_daily_rhr_missing(session) -> None:
    user = _user_with_profile(session, birth_year=2005)
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day, rhr=None, steps=0, active_calories=0)
    start = _dt(day, 6, 0)
    _add_workout(session, user, start, 180, "running")
    session.add_all(_heart_rates(user, start, [58] * 30 + [128] * 150))

    strain = _rebuilt_strain(session, user, day)

    assert strain.inputs["resting_hr_source"] == "observed_low_percentile"
    assert strain.inputs["hr_sample_count"] == 180
    assert strain.components["cardio_load"]["load_points"] > 0


def test_strain_uses_time_in_zone_intervals_when_hr_confidence_weak(session) -> None:
    user = _user_with_profile(session, birth_year=2005)
    account = _connection(session, user)
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day, rhr=None, steps=0, active_calories=0)
    upsert_raw_and_normalized(
        session,
        account=account,
        data_type="time-in-heart-rate-zone",
        data_point={
            "name": "users/me/dataTypes/time-in-heart-rate-zone/dataPoints/1",
            "timeInHeartRateZone": {
                "interval": {
                    "startTime": f"{day.isoformat()}T08:00:00Z",
                    "endTime": f"{day.isoformat()}T08:30:00Z",
                    "civilStartTime": {"date": {"year": day.year, "month": day.month, "day": day.day}},
                },
                "heartRateZoneType": "VIGOROUS",
            },
        },
    )

    strain = _rebuilt_strain(session, user, day)

    assert strain.components["source_zone_load"] is None
    assert strain.value is None
    _add_workout(session, user, _dt(day, 8), 30, "cycling")
    session.expire_all()
    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    assert strain.components["source_zone_load"]["workout_load_points"] == 51.15
    assert strain.components["source_zone_load"]["general_activity_load_points"] == 0
    assert strain.value == 51.1


def test_strain_cardio_dose_uses_sex_coefficient_and_eligibility_ramp() -> None:
    assert _cardio_k("male") == 1.92
    assert _cardio_k("female") == 1.67
    assert _cardio_k("not_specified") == 1.795
    assert _cardio_dose(0.29, _cardio_k("male")) == 0
    assert round(_cardio_dose(0.35, _cardio_k("male")), 4) == 0.2193
    assert round(_cardio_dose(0.50, _cardio_k("male")), 4) == 0.8357
    assert round(_cardio_dose(0.50, _cardio_k("female")), 4) == 0.7375


def test_strain_does_not_add_steps_or_calories_as_load(session, user) -> None:
    day = datetime.now(UTC).date() - timedelta(days=1)
    _add_summary(session, user, day, steps=20000, active_calories=1200)

    strain = _rebuilt_strain(session, user, day)

    assert strain.value is None
    assert strain.status == ScoreStatus.missing_data
    assert "daily_activity_load" not in strain.components


def test_strain_uses_session_rpe_only_for_uncovered_cardio(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_workout(session, user, _dt(day, 8), 60, "running", session_rpe=7)

    strain = _rebuilt_strain(session, user, day)

    assert strain.value == 42
    assert strain.components["cardio_load"]["rpe_fallback_load_points"] == 42
    assert strain.components["muscular_load"]["load_points"] == 0


def test_strain_counts_a_duplicate_workout_once_when_heart_rate_covers_it(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day)
    _add_hr_workout(session, user, day)
    alone = _rebuilt_strain(session, user, day).value

    _add_workout(session, user, _dt(day, 7), 30, "running", session_rpe=8)
    session.expire_all()
    strain = _rebuilt_strain(session, user, day)

    assert alone > 0
    assert strain.value == alone
    assert strain.components["rpe_load"]["load_points"] == 0
    assert strain.components["cardio_load"]["workout_coverage_ratio"] >= 0.9


@pytest.mark.parametrize(
    ("second_start", "expected"),
    [pytest.param(8, 42, id="same_time"), pytest.param(9, 84, id="separate"), pytest.param(8.5, 63, id="half")],
)
def test_strain_counts_overlapping_rated_minutes_once(session, user, second_start, expected) -> None:
    day = date.today() - timedelta(days=1)
    _add_workout(session, user, _dt(day, 8), 60, "running", session_rpe=7)
    second = _dt(day, 0) + timedelta(hours=second_start)
    _add_workout(session, user, second, 60, "running", session_rpe=7)

    assert _rebuilt_strain(session, user, day).value == expected


def test_strain_takes_a_partly_counted_overlap_off_once(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day)
    _add_workout(session, user, _dt(day, 8), 120, "running", session_rpe=7)
    watch = _add_workout(session, user, _dt(day, 9), 60, "running")
    watch.raw_summary = {"heartRateZones": [{"minutes": 0}, {"minutes": 0}, {"minutes": 60}]}
    session.add_all(_heart_rates(user, _dt(day, 9), [150] * 49))
    session.flush()
    session.expire_all()

    components = _rebuilt_strain(session, user, day).components

    assert components["source_zone_load"]["workout_load_points"] > 0
    assert components["rpe_load"]["load_points"] == pytest.approx(42, abs=0.8)


def test_strain_counts_overlapping_provider_zones_once(session, user) -> None:
    day = date.today() - timedelta(days=1)
    zones = {"heartRateZones": [{"minutes": 0}, {"minutes": 0}, {"minutes": 30}]}
    _add_workout(session, user, _dt(day, 8), 30, "running").raw_summary = zones
    alone = _rebuilt_strain(session, user, day).value

    _add_workout(session, user, _dt(day, 8), 30, "running", session_rpe=7).raw_summary = zones
    session.expire_all()

    assert alone > 0
    assert _rebuilt_strain(session, user, day).value == alone


def test_strain_estimates_a_duplicate_strength_workout_once(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_workout(session, user, _dt(day, 18), 60, "strength")
    _add_workout(session, user, _dt(day, 18), 60, "strength_training")

    strain = _rebuilt_strain(session, user, day)

    assert strain.value == 23.1
    assert len(strain.components["muscular_load"]["workouts"]) == 1
    assert len(strain.components["workout_contributions"]) == 2


def test_strain_prefers_logged_sets_to_an_overlapping_strength_estimate(session) -> None:
    user = _user_with_profile(session, weight_kg=80)
    day = date.today() - timedelta(days=1)
    catalog = ExerciseCatalogItem(
        source="custom",
        name="Back Squat",
        mechanic="compound",
        primary_muscles=["quadriceps"],
        secondary_muscles=[],
        measurement_schema="reps_load",
    )
    session.add(catalog)
    session.flush()
    _add_workout(session, user, _dt(day, 17, 55), 60, "strength_training")
    logged = _add_workout(session, user, _dt(day, 18), 45, "strength")
    _add_exercise(session, logged, catalog, [{"reps": 5, "load_value": 100, "rir": 2}])

    contributions = _rebuilt_strain(session, user, day).components["muscular_load"]["workouts"]

    sources = {item["workout_id"]: item["source"] for item in contributions}
    assert sources.pop(logged.id) == "detailed_sets"
    assert set(sources.values()) == {"generic_category_prior"}
    assert [item["active_minutes"] for item in contributions if item["workout_id"] != logged.id] == [5.2]


def test_strain_calculates_detailed_muscular_set_dose(session) -> None:
    user = _user_with_profile(session, weight_kg=80)
    day = date.today() - timedelta(days=1)
    catalog = ExerciseCatalogItem(
        source="custom",
        name="Back Squat",
        mechanic="compound",
        primary_muscles=["quadriceps", "glutes"],
        secondary_muscles=["hamstrings"],
        measurement_schema="reps_load",
    )
    session.add(catalog)
    session.flush()
    start = _dt(day, 18)
    workout = _add_workout(session, user, start, 45, "strength", session_rpe=10)
    warmup = {"set_type": "warmup", "reps": 5, "load_value": 50, "rir": 3}
    working = {"set_type": "working", "reps": 5, "load_value": 100, "rir": 2}
    exercise = _add_exercise(session, workout, catalog, [warmup, working])

    strain = _rebuilt_strain(session, user, day)
    muscular = strain.components["muscular_load"]

    assert strain.value == 5.5
    assert muscular["load_points"] == 5.47
    assert muscular["confidence"] == "strong"
    assert muscular["workouts"][0]["session_effort_modifier"] == 1
    assert muscular["workouts"][0]["exercises"][0]["e1rm_source"] == "current_session_provisional"

    old = _add_workout(session, user, start - timedelta(days=1), 30, "strength")
    _add_exercise(session, old, catalog, [{"reps": 5, "load_value": 120}])
    source = _exercise_e1rm(_loaded(session, user, day), workout, exercise, [])[1]
    assert source == "prior_90_day_best"
    old.deleted_at = datetime.now(UTC)
    assert _exercise_e1rm(_loaded(session, user, day), workout, exercise, []) == (None, "missing")


def test_strain_generic_strength_uses_category_prior(session, user) -> None:
    day = date.today() - timedelta(days=1)
    _add_workout(session, user, _dt(day, 18), 60, "strength")

    strain = _rebuilt_strain(session, user, day)
    muscular = strain.components["muscular_load"]["workouts"][0]

    assert strain.value == 23.1
    assert muscular["source"] == "generic_category_prior"
    assert muscular["category"] == "full_body"
    assert muscular["active_minutes"] == 21
    assert muscular["points_per_active_minute"] == 1.1


GOOGLE_NIGHTS = (
    {"sleep": {"interval": {"endUtcOffset": "-14400s"}}},
    {"sleep": {"interval": {"endUtcOffset": "32400s"}}},
)
APPLE_NIGHTS = (
    {"metadata": {"HKTimeZone": "America/New_York"}},
    {"metadata": {"HKTimeZone": "Asia/Tokyo"}},
)


@pytest.mark.parametrize(
    ("nights", "shift_hours"),
    [
        pytest.param(GOOGLE_NIGHTS, 13, id="google"),
        pytest.param(APPLE_NIGHTS, 13, id="apple"),
        pytest.param(({}, {}), None, id="unknown"),
        pytest.param((GOOGLE_NIGHTS[0], {}), None, id="one_unknown"),
        pytest.param((GOOGLE_NIGHTS[0], GOOGLE_NIGHTS[0]), None, id="at_home"),
        pytest.param((APPLE_NIGHTS[0], {"metadata": {"HKTimeZone": "Not/AZone"}}), None, id="invalid"),
    ],
)
def test_travel_is_detected_from_where_each_night_ended(session, user, nights, shift_hours) -> None:
    day = date(2026, 6, 17)
    for index, raw_json in enumerate(nights):
        record = RawHealthRecord(
            user_id=user.id,
            connection_id=_connection(session, user).id,
            data_type="sleep",
            source_record_id=f"night-{index}",
            raw_json=raw_json,
            content_hash=str(index),
        )
        session.add(record)
        session.flush()
        night = day - timedelta(days=1 - index)
        _add_sleep(session, user, night)
        session.flush()
        sleep = session.scalar(select(SleepSession).where(SleepSession.civil_date == night))
        sleep.raw_record_id = record.id
    session.commit()
    session.expire_all()

    for _ in range(2):
        _rebuild(session, user, day, day)

    contexts = session.scalars(select(DailyContext)).all()
    found = [(item.context_date, item.context_type, item.value["shift_hours"]) for item in contexts]
    expected = [] if shift_hours is None else [(day, "travel_timezone_shift", shift_hours)]
    assert found == expected


def test_scores_api_rebuild_and_history(session, user, auth_headers) -> None:
    day = date.today()
    _add_sleep(session, user, day)
    _add_summary(session, user, day)
    session.commit()

    response = TestClient(app).post(
        "/scores/rebuild",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )
    assert response.status_code == 200
    assert response.json()["scores_rebuilt"] == 3

    history = _get(
        user, auth_headers, "/scores/daily", start=day.isoformat(), end=day.isoformat()
    )
    assert {item["score_type"] for item in history} == {"sleep", "readiness", "strain"}

    dashboard = _get(user, auth_headers, "/dashboard/today")
    assert set(dashboard["scores"]) == {"sleep", "readiness", "strain"}


def test_dashboard_bundle_returns_frontend_dashboard_payload(session, user, auth_headers) -> None:
    day = date.today()
    _add_sleep(session, user, day)
    _add_summary(session, user, day)
    _add_hr_workout(session, user, day)
    _add_sample(session, user, "skin_temperature_variation", _dt(day, 0), 0.24, unit="celsius")
    _add_sample(session, user, "vo2_max", _dt(day, 7, 30), 48.2, unit="ml_per_kg_min")
    account = _connection(session, user)
    session.add(
        SyncCursor(
            connection_id=account.id,
            data_type="daily-summary",
            status=SyncStatus.succeeded,
            last_successful_start=day,
            last_successful_end=day,
        )
    )
    _rebuild(session, user, day, day)

    payload = _get(
        user, auth_headers, "/dashboard/bundle", date=day.isoformat(), metrics_window_days=1
    )
    summaries = payload["metric_summaries"]
    assert payload["user_id"] == user.id
    assert payload["date"] == day.isoformat()
    assert payload["profile"]["timezone"] == "UTC"
    assert len(payload["connections"]["health_connections"]) == 1
    assert payload["sync_status"][0]["status"] == "succeeded"
    assert payload["snapshot"]["metrics"]["heart_rate_variability"] == 58.0
    assert set(payload["snapshot"]["scores"]) == {"sleep", "readiness", "strain"}
    assert payload["recent_workouts"][0]["workout_type"] == "running"
    assert "title" in payload["recent_workouts"][0]
    assert payload["vo2_max"]["current"] == {
        "date": day.isoformat(),
        "value": 48.2,
        "unit": "ml_per_kg_min",
    }
    assert list(summaries) == [
        "heart_rate_variability",
        "resting_heart_rate",
        "heart_rate",
        "skin_temperature_variation",
        "oxygen_saturation",
        "respiratory_rate",
        "vo2_max",
        "sleep",
        "steps",
        "total_calories",
        "distance",
    ]
    assert summaries["total_calories"]["current"] == {
        "date": day.isoformat(),
        "value": 2300.0,
        "unit": "kcal",
    }
    assert summaries["heart_rate"]["current"]["value"] == 152.0
    assert summaries["heart_rate"]["current"]["unit"] == "bpm"
    assert summaries["heart_rate"]["current"]["date"].startswith(day.isoformat())
    assert summaries["skin_temperature_variation"]["current"] == {
        "date": day.isoformat(),
        "value": 0.24,
        "unit": "celsius",
    }
    assert len(summaries["skin_temperature_variation"]["preview_points"]) == 7
    assert summaries["vo2_max"]["preview_points"][-1]["date"] == day.isoformat()
    assert summaries["sleep"]["preview_points"] == [
        {"stage": "DEEP", "duration_minutes": 70},
        {"stage": "REM", "duration_minutes": 95},
    ]
    assert summaries["steps"]["current"]["value"] == 6500.0
    steps_week = summaries["steps"]["week_points"]
    assert [point["date"] for point in steps_week] == [
        (day - timedelta(days=offset)).isoformat() for offset in range(6, -1, -1)
    ]
    assert [point["value"] for point in steps_week] == [None] * 6 + [6500.0]
    assert len(summaries["sleep"]["week_points"]) == 7
    assert payload["data_quality"]["sections"]["sync"] == "strong"


def test_strain_detail_returns_timeframe_scoped_page_payload(session, auth_headers) -> None:
    user = _user_with_profile(session, birth_year=1990)
    anchor = datetime.now(UTC).date()
    start = anchor - timedelta(days=14)
    for offset in range(15):
        day = start + timedelta(days=offset)
        _add_sleep(session, user, day)
        _add_summary(session, user, day, steps=6500 + offset * 100)
        if offset in {3, 7, 14}:
            _add_hr_workout(session, user, day, bpm=150 + offset)

    _rebuild(session, user, start, anchor)

    payload = _detail(user, auth_headers, "strain", anchor)
    assert payload["timeframe"] == "week"
    assert payload["summary"]["title"] == "Weekly load"
    assert payload["summary"]["progress_load_points"] is not None
    assert payload["chart"]["kind"] == "daily_bars"
    assert len(payload["chart"]["points"]) == 7
    assert payload["components"]["items"]
    assert {item["key"] for item in payload["components"]["items"]} <= {
        "workouts",
        "general_activity",
    }
    assert payload["training_context"]["total_load_points"] is not None
    assert payload["guidance"]["message"]
    assert payload["data_quality"]["expected_days"] == 7
    assert payload["contributors"][0]["workout_type"] == "running"
    assert payload["contributors"][0]["strain_load_points"] > 0


def test_readiness_detail_returns_timeframe_scoped_page_payload(session, auth_headers) -> None:
    user = _user_with_profile(session, birth_year=1990)
    anchor = datetime.now(UTC).date()
    start = anchor - timedelta(days=14)
    for offset in range(15):
        day = start + timedelta(days=offset)
        _add_sleep(session, user, day, minutes_asleep=440 + offset)
        _add_summary(
            session,
            user,
            day,
            hrv=52 + offset,
            rhr=62 - min(offset, 8),
            sleep_minutes=440 + offset,
            steps=6500 + offset * 100,
        )
        _add_hr_workout(session, user, day, bpm=145 + offset % 5 * 3)

    _rebuild(session, user, start, anchor)

    payload = _detail(user, auth_headers, "readiness", anchor)
    assert payload["timeframe"] == "week"
    assert payload["summary"]["title"] == "Weekly readiness"
    assert payload["summary"]["average_score"] is not None
    assert payload["summary"]["readiness_band"] in {"high", "medium", "low"}
    assert payload["chart"]["kind"] == "daily_line"
    assert len(payload["chart"]["points"]) == 7
    assert payload["components"]["items"]
    assert {item["key"] for item in payload["components"]["items"]} == {
        "sleep_adequacy_debt",
        "autonomic_recovery",
        "recent_load_fit",
    }
    assert payload["context"]["sleep_debt_minutes_7d"] is not None
    assert payload["context"]["hrv_baseline_relation"] in BASELINE_RELATIONS
    assert payload["context"]["rhr_baseline_relation"] in BASELINE_RELATIONS
    assert payload["context"]["cardio_residual_exposure"] is not None
    assert payload["context"]["muscular_residual_exposure"] is not None
    assert payload["context"]["load_ratio"] is None
    assert payload["guidance"]["message"]
    assert payload["data_quality"]["expected_days"] == 7
    assert payload["data_quality"]["scored_days"] > 0

    unscored_payload = _detail(user, auth_headers, "readiness", anchor + timedelta(days=1))
    assert unscored_payload["context"]["sleep_debt_minutes_7d"] is not None
    assert unscored_payload["context"]["hrv_baseline_relation"] in BASELINE_RELATIONS


def test_readiness_context_uses_selected_period_aggregates(session, auth_headers) -> None:
    user = _user_with_profile(session, birth_year=1990)
    week_start = date(2026, 6, 15)
    for offset in range(7):
        day = week_start + timedelta(days=offset)
        _add_sleep(session, user, day, minutes_asleep=450)
        components = {
            "sleep_adequacy_debt": {"score": 80, "sleep_burden_minutes": 120 + offset * 10},
            "autonomic_recovery": {
                "score": 80,
                "hrv": {"score": 70, "value": 40 + offset, "baseline": 50},
                "rhr": {"score": 85, "value": 55, "baseline": 60},
            },
            "recent_load_fit": {
                "score": 90,
                "cardio": {"residual_exposure": 20 + offset * 2},
                "muscular": {"residual_exposure": 10 + offset},
                "valid_strain_days": 14 + offset,
            },
        }
        _add_score(session, user, day, "readiness", 70 + offset, components)
    session.commit()

    context = _detail(user, auth_headers, "readiness", day)["context"]
    assert context["sleep_burden_minutes"] == 150
    assert context["sleep_debt_minutes"] == 150
    assert context["sleep_debt_minutes_7d"] == 150
    assert context["sleep_debt_period_days"] == 7
    assert context["hrv_baseline_relation"] == "below_baseline"
    assert context["rhr_baseline_relation"] == "below_baseline"
    assert context["cardio_residual_exposure"] == 26
    assert context["muscular_residual_exposure"] == 13
    assert context["load_ratio"] is None
    assert context["yesterday_load"] is None
    assert context["valid_strain_days"] == 20


def test_readiness_detail_returns_yearly_monthly_averages(session, auth_headers) -> None:
    user = _user_with_profile(session, birth_year=1990)
    start = date(2026, 9, 1)
    anchor = start + timedelta(days=15)
    for offset in range(0, 16):
        day = start + timedelta(days=offset)
        _add_sleep(session, user, day)
        _add_summary(session, user, day, hrv=54 + (offset % 12), rhr=58 - (offset % 5))
        _add_hr_workout(session, user, day, bpm=145 + offset % 5 * 3)

    _rebuild(session, user, start, anchor)

    payload = _detail(user, auth_headers, "readiness", anchor, timeframe="year")
    assert payload["chart"]["kind"] == "monthly_average_scores"
    assert payload["summary"]["trend"] is None
    assert len(payload["chart"]["points"]) == 12
    scored_month = next(
        point for point in payload["chart"]["points"] if point["average_score"] is not None
    )
    assert scored_month["month_start_date"] == start.isoformat()


def test_strain_requires_same_minute_movement_except_inside_workouts(session, user) -> None:
    account = _connection(session, user)
    day = date(2026, 9, 7)
    start = _dt(day, 8)
    records = [
        HighVolumeRecord(
            data_type="steps", metric="steps", value=10, unit="count",
            source_platform="FITBIT", source_device=None, civil_date=day,
            start_time=start, end_time=start + timedelta(minutes=1),
        ),
        HighVolumeRecord(
            data_type="steps", metric="steps", value=100, unit="count",
            source_platform="HEALTH_KIT", source_device=None, civil_date=day,
            start_time=start, end_time=start + timedelta(hours=1),
        ),
    ]
    replace_high_volume_rollups(session, account=account, metric="steps", records=records,
                                range_start=start, range_end=start + timedelta(hours=1))
    movement = _movement_minutes(_loaded(session, user, day), day)
    assert len(movement) == 1
    # SQLite returns naive timestamps; keep the test samples aligned with stored evidence.
    start = next(iter(movement))
    samples = [MetricSample(observed_at=start + timedelta(minutes=i), value=140) for i in range(61)]
    options = dict(movement_minutes=movement, rhr=60, max_hr=200, sex=None)
    incidental = _cardio_load_from_hr(samples, [], **options)
    assert incidental["covered_minutes"] == 1
    assert incidental["general_activity_load_points"] > 0
    gym = Workout(id="gym", start_time=start + timedelta(minutes=30),
                  end_time=start + timedelta(minutes=40))
    with_gym = _cardio_load_from_hr(samples, [gym], **options)
    assert with_gym["covered_minutes"] == 11
    assert with_gym["workout_load_points"] > 0
    assert with_gym["general_activity_load_points"] == incidental["general_activity_load_points"]
    still = _cardio_load_from_hr(samples, [], **(options | {"movement_minutes": set()}))
    assert still["load_points"] == 0


def test_rest_day_confidence_uses_hr_coverage_and_keeps_zero_load(session, user) -> None:
    day = date(2026, 9, 7)
    start = _dt(day, 0)
    samples = _heart_rates(user, start, [140] * 721)
    options = dict(movement_minutes=set(), rhr=60, max_hr=200, sex=None)
    rest = _cardio_load_from_hr(samples, [], **options)
    assert rest["confidence"] == "strong"
    assert rest["hr_covered_minutes"] == 720
    assert rest["covered_minutes"] == 0
    assert rest["load_points"] == 0
    assert _cardio_load_from_hr(samples[:61], [], **options)["confidence"] == "weak"
    active = _cardio_load_from_hr(
        samples, [], **(options | {"movement_minutes": {item.observed_at for item in samples}})
    )
    assert active["confidence"] == rest["confidence"]
    assert active["load_points"] > 0

    session.add_all(samples)
    session.add(DailySummary(user_id=user.id, summary_date=day, resting_heart_rate=60))
    strain = _upsert_strain_score(_loaded(session, user, day), day)
    assert strain.status == ScoreStatus.scored
    assert strain.value == 0
    assert strain.data_quality == "strong"


def test_historical_edit_rebuilds_later_baseline_and_preserves_earlier_scores(session, user):
    edited = date(2026, 6, 1)
    previous_day = edited - timedelta(days=1)
    dependent_day = edited + timedelta(days=30)
    for day in (previous_day, edited, dependent_day):
        rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    earlier = _score(session, user, "sleep", previous_day)
    stamp = earlier.computed_at
    _add_sample(session, user, "resting_heart_rate", _dt(edited, 8), 55)
    rebuild_after_health_edit(session, user_id=user.id, days={edited})
    baseline = _baseline(session, user.id, dependent_day, "resting_heart_rate")
    assert baseline.valid_day_count == 1
    assert earlier.computed_at == stamp
    assert session.scalar(select(DailyScore).where(DailyScore.score_date > dependent_day)) is None


def _rebuild_query_count(session, history_days: int) -> int:
    user = _user_with_profile(session)
    account = _connection(session, user)
    end = date.today() - timedelta(days=1)
    for offset in range(history_days):
        day = end - timedelta(days=offset)
        _add_sleep(session, user, day)
        _add_summary(session, user, day)
        for metric in ("heart_rate_variability", "resting_heart_rate"):
            record = RawHealthRecord(
                user_id=user.id,
                connection_id=account.id,
                data_type=metric,
                source_record_id=f"{user.id}-{metric}-{day}",
                source_platform="FITBIT",
                raw_json={},
                content_hash="hash",
            )
            session.add(record)
            session.flush()
            _add_sample(
                session,
                user,
                metric,
                _dt(day, 3),
                58,
                raw_record_id=record.id,
                measurement_type="rmssd" if metric == "heart_rate_variability" else None,
                source_platform="FITBIT",
            )
    session.commit()
    user_id = user.id
    session.expunge_all()

    statements = []

    def record_statement(*args) -> None:
        statements.append(args[2])

    event.listen(engine, "before_cursor_execute", record_statement)
    try:
        rebuild_after_health_edit(session, user_id=user_id, days={end})
    finally:
        event.remove(engine, "before_cursor_execute", record_statement)
    baseline = _baseline(session, user_id, end, "resting_heart_rate")
    assert baseline.valid_day_count == min(history_days - 1, 60)
    return len(statements)


def test_one_day_rebuild_query_count_does_not_grow_with_history(session) -> None:
    three_weeks = _rebuild_query_count(session, 21)

    assert three_weeks <= 60
    assert _rebuild_query_count(session, 84) == three_weeks


def test_equally_common_sources_resolve_to_the_first_stored_sample(session, user) -> None:
    day = date(2026, 6, 1)
    _add_summary(session, user, day)
    for device in ("Zephyr", "Aria"):
        _add_sample(
            session,
            user,
            "resting_heart_rate",
            _dt(day, 3),
            56,
            source_platform="FITBIT",
            source_device=device,
        )

    next_day = day + timedelta(days=1)
    _rebuild(session, user, next_day, next_day)
    baseline = _baseline(session, user.id, next_day, "resting_heart_rate")
    assert baseline.metadata_json["source"] == "unknown_account:FITBIT:Zephyr"
