from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta

from fastapi.testclient import TestClient
from sqlalchemy import event, select

from app.db.session import engine
from app.main import app
from app.models import (
    DailyBaseline,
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
from app.services.scores import (
    BASELINE_VERSION,
    READINESS_SCORE_VERSION,
    SLEEP_SCORE_VERSION,
    STRAIN_LOAD_VERSION,
    rebuild_after_health_edit,
    rebuild_daily_baselines,
    rebuild_derived_scores,
)
from app.services.normalization import upsert_raw_and_normalized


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
            oxygen_saturation=97,
            respiratory_rate=14.5,
            sleep_minutes=sleep_minutes,
            workout_count=0,
            data_quality="strong",
        )
    )


def _add_hr_workout(session, user: User, day: date, *, bpm: float = 152) -> None:
    start = _dt(day, 7, 0)
    end = start + timedelta(minutes=30)
    session.add(
        Workout(
            user_id=user.id,
            workout_type="running",
            start_time=start,
            end_time=end,
            civil_date=day,
            duration_seconds=1800,
            raw_summary={},
        )
    )
    for index in range(31):
        session.add(
            MetricSample(
                user_id=user.id,
                metric="heart_rate",
                observed_at=start + timedelta(minutes=index),
                civil_date=day,
                value=bpm,
                unit="bpm",
            )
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


def test_scores_wait_for_required_sleep(session) -> None:
    user = _user_with_profile(session)
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day, sleep_minutes=0)

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    sleep = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_type == "sleep",
        )
    )
    readiness = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_type == "readiness",
        )
    )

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

    sleep = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == today,
            DailyScore.score_type == "sleep",
            DailyScore.algorithm_version == SLEEP_SCORE_VERSION,
        )
    )
    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == today,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )
    readiness = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == today,
            DailyScore.score_type == "readiness",
            DailyScore.algorithm_version == READINESS_SCORE_VERSION,
        )
    )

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
        reference_day = day - timedelta(days=offset)
        reference_start = _dt(reference_day, 1, 0)
        reference_cursor = reference_start
        reference_timeline = []
        for stage, minutes in [("AWAKE", 20), ("LIGHT", 255), ("DEEP", 80), ("REM", 85)]:
            reference_end = reference_cursor + timedelta(minutes=minutes)
            reference_timeline.append(
                {
                    "stage": stage,
                    "startTime": reference_cursor.isoformat().replace("+00:00", "Z"),
                    "endTime": reference_end.isoformat().replace("+00:00", "Z"),
                }
            )
            reference_cursor = reference_end
        session.add(
            SleepSession(
                user_id=user.id,
                start_time=reference_start,
                end_time=reference_cursor,
                civil_date=reference_day,
                minutes_asleep=420,
                minutes_awake=20,
                minutes_in_sleep_period=440,
                stages_summary=[],
                stages=reference_timeline,
                is_main_sleep=True,
            )
        )
        _add_summary(session, user, reference_day, sleep_minutes=420)
    start = _dt(day, 2, 28)
    stages = [
        ("AWAKE", 35),
        ("LIGHT", 188),
        ("DEEP", 87),
        ("REM", 64),
    ]
    cursor = start
    timeline = []
    for stage, minutes in stages:
        next_cursor = cursor + timedelta(minutes=minutes)
        timeline.append(
            {
                "stage": stage,
                "startTime": cursor.isoformat().replace("+00:00", "Z"),
                "endTime": next_cursor.isoformat().replace("+00:00", "Z"),
            }
        )
        cursor = next_cursor
    session.add(
        SleepSession(
            user_id=user.id,
            start_time=start,
            end_time=cursor,
            civil_date=day,
            minutes_asleep=340,
            minutes_awake=35,
            minutes_in_sleep_period=375,
            stages_summary=[
                {"type": "AWAKE", "minutes": "35", "count": "1"},
                {"type": "LIGHT", "minutes": "188", "count": "1"},
                {"type": "DEEP", "minutes": "87", "count": "1"},
                {"type": "REM", "minutes": "64", "count": "1"},
                {"type": "AWAKE", "minutes": "35", "count": "1"},
                {"type": "LIGHT", "minutes": "188", "count": "1"},
                {"type": "DEEP", "minutes": "87", "count": "1"},
                {"type": "REM", "minutes": "64", "count": "1"},
            ],
            stages=timeline,
            is_main_sleep=True,
        )
    )
    _add_summary(session, user, day, sleep_minutes=340)

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    sleep = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "sleep",
            DailyScore.algorithm_version == SLEEP_SCORE_VERSION,
        )
    )

    stages_component = sleep.components["stages"]
    assert stages_component["rem_minutes"] == 64
    assert stages_component["deep_minutes"] == 87
    assert stages_component["rem_percent"] == 0.188
    assert stages_component["deep_percent"] == 0.256
    assert stages_component["reference_nights"] == 14
    assert stages_component["timeline_coverage"] == 0.997


def test_sleep_duration_uses_full_shortfall_anchors() -> None:
    from app.services.scores import _duration_score

    assert _duration_score(450, 480)["score"] == 94
    assert _duration_score(390, 480)["score"] == 70
    assert _duration_score(270, 480)["score"] == 20
    assert _duration_score(450, 480)["allowance_minutes"] == 0
    assert _duration_score(600, 480)["unusually_long"] is False
    assert _duration_score(601, 480)["unusually_long"] is True


def test_sleep_stages_are_a_direct_five_percent_component() -> None:
    from app.services.sleep_scores import _stage_adjusted_sleep_score

    assert _stage_adjusted_sleep_score(80, {"score": 100}) == 81
    assert _stage_adjusted_sleep_score(80, {"score": 40}) == 78
    assert _stage_adjusted_sleep_score(80, None) == 80


def test_sleep_continuity_uses_waso_and_fragmentation_caps() -> None:
    from app.services.scores import _continuity_score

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
    session,
) -> None:
    from app.services.readiness_scores import _readiness_sleep_component

    user = _user_with_profile(session)
    end = date.today() - timedelta(days=1)
    for offset in range(7, -1, -1):
        _add_sleep(session, user, end - timedelta(days=offset), minutes_asleep=420, minutes_awake=20)
    session.flush()
    profile = session.scalar(select(UserProfile).where(UserProfile.user_id == user.id))
    sleep = session.scalar(
        select(SleepSession).where(
            SleepSession.user_id == user.id,
            SleepSession.civil_date == end,
        )
    )

    component = _readiness_sleep_component(session, user.id, profile, end, sleep)

    assert component["duration"]["shortfall_minutes"] == 60
    assert component["sleep_burden_minutes"] == 170.9
    assert component["burden_before_latest_shortfall_minutes"] == 140.9
    assert component["missing_sleep_nights_7d"] == 0
    assert component["score"] == 87.4
    assert component["duration_ceiling"] == 99


def test_readiness_autonomic_recovery_uses_current_and_three_night_deviations(session) -> None:
    from app.services.readiness_scores import _autonomic_component

    user = _user_with_profile(session)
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
    session.flush()

    component = _autonomic_component(session, user.id, end)

    assert component["score"] == 65
    assert component["hrv"]["current_z"] == -1
    assert component["hrv"]["recent_valid_nights"] == 3
    assert component["hrv"]["favourable_deviation"] == -1
    assert component["rhr"]["adverse_deviation"] == 1


def test_readiness_load_recovery_weights_the_more_affected_channel(session) -> None:
    from app.services.readiness_scores import _load_recovery_component

    user = _user_with_profile(session)
    day = date.today() - timedelta(days=1)
    cardio_loads = [200, 100, 0]
    muscular_loads = [0, 100, 0]
    for offset, (cardio, muscular) in enumerate(zip(cardio_loads, muscular_loads), start=1):
        session.add(
            DailyScore(
                user_id=user.id,
                score_date=day - timedelta(days=offset),
                score_type="strain",
                algorithm_version=STRAIN_LOAD_VERSION,
                value=cardio + muscular,
                value_unit="load_points",
                status=ScoreStatus.scored,
                confidence_phase="calibrating",
                data_quality="strong",
                components={
                    "cardio_load": {
                        "load_points": cardio,
                        "confidence": "strong",
                    },
                    "muscular_load": {
                        "load_points": muscular,
                        "confidence": "strong",
                        "workouts": [],
                    },
                },
            )
        )
    _add_baseline(
        session,
        user,
        day,
        "cardio_residual_exposure",
        centre=100,
        spread=50,
    )
    _add_baseline(
        session,
        user,
        day,
        "muscular_residual_exposure",
        centre=10,
        spread=10,
    )
    session.flush()

    component = _load_recovery_component(session, user.id, day)

    assert component["cardio"]["residual_exposure"] == 150
    assert component["cardio"]["score"] == 75
    assert component["muscular"]["residual_exposure"] == 30
    assert component["muscular"]["score"] == 55
    assert component["score"] == 61


def test_readiness_anomaly_modifier_requires_persistence_and_caps_severe_oxygen(session) -> None:
    from app.services.readiness_scores import _anomaly_component

    user = _user_with_profile(session)
    day = date.today() - timedelta(days=1)
    for current in (day - timedelta(days=1), day):
        _add_summary(session, user, current)
        _add_baseline(
            session,
            user,
            current,
            "respiratory_rate",
            centre=14,
            spread=1,
            upper=16,
        )
        _add_baseline(
            session,
            user,
            current,
            "oxygen_saturation",
            centre=97,
            spread=1,
            lower=94,
            upper=100,
        )
    session.flush()
    summaries = session.scalars(
        select(DailySummary)
        .where(DailySummary.user_id == user.id)
        .order_by(DailySummary.summary_date)
    ).all()
    for summary in summaries:
        summary.respiratory_rate = 17
    summaries[-1].oxygen_saturation = 89
    session.flush()

    component = _anomaly_component(session, user.id, day, {"score": 65})

    assert component["respiratory_group"]["persistent"] is True
    assert component["penalty"] == 10
    assert component["readiness_cap"] == 40
    assert component["cap_reason"] == "severe_oxygen_warning"


def test_personal_baselines_use_metric_specific_calculations(session) -> None:
    user = _user_with_profile(session)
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
    session.flush()

    profile = session.scalar(select(UserProfile).where(UserProfile.user_id == user.id))
    rebuild_daily_baselines(
        session,
        user_id=user.id,
        profile=profile,
        baseline_date=baseline_day,
    )

    baselines = {
        item.metric: item
        for item in session.scalars(
            select(DailyBaseline).where(
                DailyBaseline.user_id == user.id,
                DailyBaseline.baseline_date == baseline_day,
                DailyBaseline.algorithm_version == BASELINE_VERSION,
            )
        ).all()
    }
    start = baselines["sleep_start_minute"]
    assert min(start.median_value, 1440 - start.median_value) <= 10
    assert start.metadata_json["method"] == "day_type_circular_median_mad"
    assert start.metadata_json["day_type"] == "workday"

    hrv = baselines["heart_rate_variability"]
    assert hrv.metadata_json["transform"] == "natural_log_rmssd"
    assert round(hrv.median_value, 4) == 50
    assert hrv.metadata_json["recent_trend"]["valid_readings"] == 7


def test_oxygen_baseline_uses_lower_tail_not_symmetric_bounds(session) -> None:
    user = _user_with_profile(session)
    baseline_day = date(2026, 7, 20)
    values = [90.0, 96.0, 97.0, 98.0, 99.0]
    for offset, value in enumerate(values, start=1):
        day = baseline_day - timedelta(days=offset)
        _add_summary(session, user, day)
        session.flush()
        summary = session.scalar(
            select(DailySummary).where(
                DailySummary.user_id == user.id,
                DailySummary.summary_date == day,
            )
        )
        summary.oxygen_saturation = value
    session.flush()
    profile = session.scalar(select(UserProfile).where(UserProfile.user_id == user.id))

    rebuild_daily_baselines(
        session,
        user_id=user.id,
        profile=profile,
        baseline_date=baseline_day,
    )
    baseline = session.scalar(
        select(DailyBaseline).where(
            DailyBaseline.user_id == user.id,
            DailyBaseline.baseline_date == baseline_day,
            DailyBaseline.metric == "oxygen_saturation",
            DailyBaseline.algorithm_version == BASELINE_VERSION,
        )
    )
    assert baseline.median_value == 97
    assert baseline.lower_bound == 92.4
    assert baseline.upper_bound == 100
    assert baseline.metadata_json["one_sided"] == "lower"


def test_strain_uses_observed_resting_hr_when_daily_rhr_missing(session) -> None:
    user = _user_with_profile(session, birth_year=2005)
    day = date.today() - timedelta(days=1)
    _add_summary(session, user, day, rhr=None, steps=0, active_calories=0)
    start = _dt(day, 6, 0)
    session.add(
        Workout(
            user_id=user.id,
            workout_type="running",
            start_time=start,
            end_time=start + timedelta(hours=3),
            civil_date=day,
            duration_seconds=10800,
            raw_summary={},
        )
    )
    for index in range(180):
        bpm = 58 if index < 30 else 128
        session.add(
            MetricSample(
                user_id=user.id,
                metric="heart_rate",
                observed_at=start + timedelta(minutes=index),
                civil_date=day,
                value=bpm,
                unit="bpm",
            )
        )

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )

    assert strain.inputs["resting_hr_source"] == "observed_low_percentile"
    assert strain.inputs["hr_sample_count"] == 180
    assert strain.components["cardio_load"]["load_points"] > 0


def test_strain_uses_time_in_zone_intervals_when_hr_confidence_weak(session) -> None:
    user = _user_with_profile(session, birth_year=2005)
    account = session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))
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

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )

    assert strain.components["source_zone_load"] is None
    assert strain.value is None
    workout = Workout(
        user_id=user.id, workout_type="cycling", civil_date=day,
        start_time=_dt(day, 8), end_time=_dt(day, 8, 30),
        duration_seconds=1800, raw_summary={},
    )
    session.add(workout)
    session.flush()
    session.expire_all()
    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    assert strain.components["source_zone_load"]["workout_load_points"] == 51.15
    assert strain.components["source_zone_load"]["general_activity_load_points"] == 0
    assert strain.value == 51.1


def test_strain_cardio_dose_uses_sex_coefficient_and_eligibility_ramp() -> None:
    from app.services.strain_scores import _cardio_dose, _cardio_k

    assert _cardio_k("male") == 1.92
    assert _cardio_k("female") == 1.67
    assert _cardio_k("not_specified") == 1.795
    assert _cardio_dose(0.29, _cardio_k("male")) == 0
    assert round(_cardio_dose(0.35, _cardio_k("male")), 4) == 0.2193
    assert round(_cardio_dose(0.50, _cardio_k("male")), 4) == 0.8357
    assert round(_cardio_dose(0.50, _cardio_k("female")), 4) == 0.7375


def test_strain_does_not_add_steps_or_calories_as_load(session) -> None:
    user = _user_with_profile(session)
    day = datetime.now(UTC).date() - timedelta(days=1)
    _add_summary(session, user, day, steps=20000, active_calories=1200)

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )

    assert strain.value is None
    assert strain.status == ScoreStatus.missing_data
    assert "daily_activity_load" not in strain.components


def test_strain_uses_session_rpe_only_for_uncovered_cardio(session) -> None:
    user = _user_with_profile(session)
    day = date.today() - timedelta(days=1)
    start = _dt(day, 8)
    session.add(
        Workout(
            user_id=user.id,
            workout_type="running",
            start_time=start,
            end_time=start + timedelta(hours=1),
            civil_date=day,
            duration_seconds=3600,
            session_rpe=7,
            raw_summary={},
        )
    )

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )

    assert strain.value == 42
    assert strain.components["cardio_load"]["rpe_fallback_load_points"] == 42
    assert strain.components["muscular_load"]["load_points"] == 0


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
    workout = Workout(
        user_id=user.id,
        workout_type="strength",
        start_time=start,
        end_time=start + timedelta(minutes=45),
        civil_date=day,
        duration_seconds=2700,
        session_rpe=10,
        raw_summary={},
    )
    session.add(workout)
    session.flush()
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
        [
            WorkoutSet(
                workout_exercise_id=exercise.id,
                order_index=0,
                set_type="warmup",
                status="completed",
                reps=5,
                load_value=50,
                load_unit="kg",
                rir=3,
            ),
            WorkoutSet(
                workout_exercise_id=exercise.id,
                order_index=1,
                set_type="working",
                status="completed",
                reps=5,
                load_value=100,
                load_unit="kg",
                rir=2,
            ),
        ]
    )

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )
    muscular = strain.components["muscular_load"]

    assert strain.value == 5.5
    assert muscular["load_points"] == 5.47
    assert muscular["confidence"] == "strong"
    assert muscular["workouts"][0]["session_effort_modifier"] == 1
    assert muscular["workouts"][0]["exercises"][0]["e1rm_source"] == "current_session_provisional"

    from app.services.strain_scores import _exercise_e1rm

    old = Workout(user_id=user.id, start_time=start - timedelta(days=1),
                  end_time=start - timedelta(days=1) + timedelta(minutes=30),
                  civil_date=day - timedelta(days=1), status="completed")
    session.add(old)
    session.flush()
    old_exercise = WorkoutExercise(workout_id=old.id, exercise_id=catalog.id,
                                   order_index=0, name_snapshot=catalog.name,
                                   measurement_schema="reps_load")
    session.add(old_exercise)
    session.flush()
    session.add(WorkoutSet(workout_exercise_id=old_exercise.id, order_index=0,
                           status="completed", reps=5, load_value=120, load_unit="kg"))
    session.flush()
    profile = session.scalar(select(UserProfile).where(UserProfile.user_id == user.id))
    assert _exercise_e1rm(session, workout, exercise, [], profile)[1] == "prior_90_day_best"
    old.deleted_at = datetime.now(UTC)
    session.flush()
    assert _exercise_e1rm(session, workout, exercise, [], profile) == (None, "missing")


def test_strain_generic_strength_uses_category_prior(session) -> None:
    user = _user_with_profile(session)
    day = date.today() - timedelta(days=1)
    start = _dt(day, 18)
    session.add(
        Workout(
            user_id=user.id,
            workout_type="strength",
            start_time=start,
            end_time=start + timedelta(hours=1),
            civil_date=day,
            duration_seconds=3600,
            raw_summary={},
        )
    )

    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    strain = session.scalar(
        select(DailyScore).where(
            DailyScore.user_id == user.id,
            DailyScore.score_date == day,
            DailyScore.score_type == "strain",
            DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
        )
    )
    muscular = strain.components["muscular_load"]["workouts"][0]

    assert strain.value == 23.1
    assert muscular["source"] == "generic_category_prior"
    assert muscular["category"] == "full_body"
    assert muscular["active_minutes"] == 21
    assert muscular["points_per_active_minute"] == 1.1


def test_scores_api_rebuild_and_history(session, auth_headers) -> None:
    user = _user_with_profile(session)
    day = date.today()
    _add_sleep(session, user, day)
    _add_summary(session, user, day)
    session.commit()

    client = TestClient(app)
    response = client.post(
        "/scores/rebuild",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )
    assert response.status_code == 200
    assert response.json()["scores_rebuilt"] == 3

    history = client.get(
        "/scores/daily",
        params={"start": day.isoformat(), "end": day.isoformat()},
        headers=auth_headers(user),
    )
    assert history.status_code == 200
    payload = history.json()
    assert {item["score_type"] for item in payload} == {"sleep", "readiness", "strain"}

    dashboard = client.get("/dashboard/today", headers=auth_headers(user))
    assert dashboard.status_code == 200
    assert set(dashboard.json()["scores"]) == {"sleep", "readiness", "strain"}


def test_dashboard_bundle_returns_frontend_dashboard_payload(session, auth_headers) -> None:
    user = _user_with_profile(session)
    day = date.today()
    _add_sleep(session, user, day)
    _add_summary(session, user, day)
    _add_hr_workout(session, user, day)
    session.add(
        MetricSample(
            user_id=user.id,
            metric="skin_temperature_variation",
            observed_at=_dt(day, 0),
            civil_date=day,
            value=0.24,
            unit="celsius",
        )
    )
    session.add(
        MetricSample(
            user_id=user.id,
            metric="vo2_max",
            observed_at=_dt(day, 7, 30),
            civil_date=day,
            value=48.2,
            unit="ml_per_kg_min",
        )
    )
    account = session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))
    session.add(
        SyncCursor(
            connection_id=account.id,
            data_type="daily-summary",
            status=SyncStatus.succeeded,
            last_successful_start=day,
            last_successful_end=day,
        )
    )
    rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    session.commit()

    response = TestClient(app).get(
        "/dashboard/bundle",
        params={"date": day.isoformat(), "metrics_window_days": 1},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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
    assert list(payload["metric_summaries"]) == [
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
    assert payload["metric_summaries"]["total_calories"]["current"] == {
        "date": day.isoformat(),
        "value": 2300.0,
        "unit": "kcal",
    }
    assert payload["metric_summaries"]["heart_rate"]["current"]["value"] == 152.0
    assert payload["metric_summaries"]["heart_rate"]["current"]["unit"] == "bpm"
    assert payload["metric_summaries"]["heart_rate"]["current"]["date"].startswith(day.isoformat())
    assert payload["metric_summaries"]["skin_temperature_variation"]["current"] == {
        "date": day.isoformat(),
        "value": 0.24,
        "unit": "celsius",
    }
    assert len(payload["metric_summaries"]["skin_temperature_variation"]["preview_points"]) == 7
    assert payload["metric_summaries"]["vo2_max"]["preview_points"][-1]["date"] == day.isoformat()
    assert payload["metric_summaries"]["sleep"]["preview_points"] == [
        {"stage": "DEEP", "duration_minutes": 70},
        {"stage": "REM", "duration_minutes": 95},
    ]
    assert payload["metric_summaries"]["steps"]["current"]["value"] == 6500.0
    steps_week = payload["metric_summaries"]["steps"]["week_points"]
    assert [point["date"] for point in steps_week] == [
        (day - timedelta(days=offset)).isoformat() for offset in range(6, -1, -1)
    ]
    assert [point["value"] for point in steps_week] == [None] * 6 + [6500.0]
    assert len(payload["metric_summaries"]["sleep"]["week_points"]) == 7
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

    rebuild_derived_scores(session, user_id=user.id, start=start, end=anchor)
    session.commit()

    response = TestClient(app).get(
        "/strain/detail",
        params={"date": anchor.isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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

    rebuild_derived_scores(session, user_id=user.id, start=start, end=anchor)
    session.commit()

    response = TestClient(app).get(
        "/readiness/detail",
        params={"date": anchor.isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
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
    assert payload["context"]["hrv_baseline_relation"] in {
        "above_baseline",
        "below_baseline",
        "at_baseline",
    }
    assert payload["context"]["rhr_baseline_relation"] in {
        "above_baseline",
        "below_baseline",
        "at_baseline",
    }
    assert payload["context"]["cardio_residual_exposure"] is not None
    assert payload["context"]["muscular_residual_exposure"] is not None
    assert payload["context"]["load_ratio"] is None
    assert payload["guidance"]["message"]
    assert payload["data_quality"]["expected_days"] == 7
    assert payload["data_quality"]["scored_days"] > 0

    unscored_response = TestClient(app).get(
        "/readiness/detail",
        params={"date": (anchor + timedelta(days=1)).isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )
    assert unscored_response.status_code == 200
    unscored_payload = unscored_response.json()
    assert unscored_payload["context"]["sleep_debt_minutes_7d"] is not None
    assert unscored_payload["context"]["hrv_baseline_relation"] in {
        "above_baseline",
        "below_baseline",
        "at_baseline",
    }


def test_readiness_context_uses_selected_period_aggregates(session, auth_headers) -> None:
    user = _user_with_profile(session, birth_year=1990)
    week_start = date(2026, 6, 15)
    for offset in range(7):
        day = week_start + timedelta(days=offset)
        _add_sleep(session, user, day, minutes_asleep=450)
        session.add(
            DailyScore(
                user_id=user.id,
                score_date=day,
                score_type="readiness",
                algorithm_version=READINESS_SCORE_VERSION,
                value=70 + offset,
                value_unit="score_0_100",
                status=ScoreStatus.scored,
                confidence_phase="strong",
                data_quality="strong",
                components={
                    "sleep_adequacy_debt": {
                        "score": 80,
                        "sleep_burden_minutes": 120 + offset * 10,
                    },
                    "autonomic_recovery": {
                        "score": 80,
                        "hrv": {
                            "score": 70,
                            "value": 40 + offset,
                            "baseline": 50,
                        },
                        "rhr": {
                            "score": 85,
                            "value": 55,
                            "baseline": 60,
                        },
                    },
                    "recent_load_fit": {
                        "score": 90,
                        "cardio": {"residual_exposure": 20 + offset * 2},
                        "muscular": {"residual_exposure": 10 + offset},
                        "valid_strain_days": 14 + offset,
                    },
                },
                inputs={},
                reasons=[],
            )
        )
    session.commit()

    response = TestClient(app).get(
        "/readiness/detail",
        params={"date": (week_start + timedelta(days=6)).isoformat(), "timeframe": "week"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    context = response.json()["context"]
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

    rebuild_derived_scores(session, user_id=user.id, start=start, end=anchor)
    session.commit()

    response = TestClient(app).get(
        "/readiness/detail",
        params={"date": anchor.isoformat(), "timeframe": "year"},
        headers=auth_headers(user),
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["chart"]["kind"] == "monthly_average_scores"
    assert payload["summary"]["trend"] is None
    assert len(payload["chart"]["points"]) == 12
    scored_month = next(point for point in payload["chart"]["points"] if point["average_score"] is not None)
    assert scored_month["month_start_date"] == start.isoformat()


def test_strain_requires_same_minute_movement_except_inside_workouts(session) -> None:
    from app.services.metric_rollups import HighVolumeRecord, replace_high_volume_rollups
    from app.services.strain_scores import _cardio_load_from_hr, _movement_minutes

    user = _user_with_profile(session)
    account = session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))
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
    movement = _movement_minutes(session, user.id, day)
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
    assert _cardio_load_from_hr(samples, [], **(options | {"movement_minutes": set()}))["load_points"] == 0


def test_rest_day_confidence_uses_hr_coverage_and_keeps_zero_load(session) -> None:
    from app.services.strain_scores import _cardio_load_from_hr, _upsert_strain_score

    user = _user_with_profile(session)
    day = date(2026, 9, 7)
    start = _dt(day, 0)
    samples = [
        MetricSample(user_id=user.id, metric="heart_rate", civil_date=day,
                     observed_at=start + timedelta(minutes=i), value=140, unit="bpm")
        for i in range(721)
    ]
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
    session.flush()
    strain = _upsert_strain_score(session, user_id=user.id, profile=user.profile, day=day)
    assert strain.status == ScoreStatus.scored
    assert strain.value == 0
    assert strain.data_quality == "strong"


def test_historical_edit_rebuilds_later_baseline_and_preserves_earlier_scores(session):
    user = _user_with_profile(session)
    edited = date(2026, 6, 1)
    previous_day = edited - timedelta(days=1)
    dependent_day = edited + timedelta(days=30)
    for day in (previous_day, edited, dependent_day):
        rebuild_derived_scores(session, user_id=user.id, start=day, end=day)
    earlier = session.scalar(select(DailyScore).where(
        DailyScore.user_id == user.id, DailyScore.score_date == previous_day,
        DailyScore.score_type == "sleep",
    ))
    stamp = earlier.computed_at
    session.add(MetricSample(
        user_id=user.id, metric="resting_heart_rate",
        observed_at=_dt(edited, 8), civil_date=edited, value=55, unit="bpm",
    ))
    rebuild_after_health_edit(session, user_id=user.id, days={edited})
    baseline = session.scalar(select(DailyBaseline).where(
        DailyBaseline.user_id == user.id, DailyBaseline.baseline_date == dependent_day,
        DailyBaseline.metric == "resting_heart_rate",
    ))
    assert baseline.valid_day_count == 1
    assert earlier.computed_at == stamp
    assert session.scalar(select(DailyScore).where(DailyScore.score_date > dependent_day)) is None


def _rebuild_query_count(session, history_days: int) -> int:
    user = _user_with_profile(session)
    account = session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))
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
            session.add(
                MetricSample(
                    user_id=user.id,
                    raw_record_id=record.id,
                    metric=metric,
                    measurement_type="rmssd" if metric == "heart_rate_variability" else None,
                    observed_at=_dt(day, 3),
                    civil_date=day,
                    value=58,
                    unit="unit",
                    source_platform="FITBIT",
                )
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
    baseline = session.scalar(select(DailyBaseline).where(
        DailyBaseline.user_id == user_id, DailyBaseline.baseline_date == end,
        DailyBaseline.metric == "resting_heart_rate",
    ))
    assert baseline.valid_day_count == min(history_days - 1, 60)
    return len(statements)


def test_one_day_rebuild_query_count_does_not_grow_with_history(session) -> None:
    three_weeks = _rebuild_query_count(session, 21)

    assert three_weeks <= 60
    assert _rebuild_query_count(session, 84) == three_weeks


def test_equally_common_sources_resolve_to_the_first_stored_sample(session) -> None:
    user = _user_with_profile(session)
    day = date(2026, 6, 1)
    _add_summary(session, user, day)
    for device in ("Zephyr", "Aria"):
        session.add(
            MetricSample(
                user_id=user.id,
                metric="resting_heart_rate",
                observed_at=_dt(day, 3),
                civil_date=day,
                value=56,
                unit="bpm",
                source_platform="FITBIT",
                source_device=device,
            )
        )
        session.flush()

    rebuild_derived_scores(session, user_id=user.id, start=day + timedelta(days=1), end=day + timedelta(days=1))

    baseline = session.scalar(select(DailyBaseline).where(
        DailyBaseline.user_id == user.id, DailyBaseline.metric == "resting_heart_rate",
    ))
    assert baseline.metadata_json["source"] == "unknown_account:FITBIT:Zephyr"
