import argparse
import json
import random
from datetime import UTC, date, datetime, time, timedelta
from pathlib import Path

from sqlalchemy import column, func, select, table, text, update

from app.db.sealed_json import SealedJSON
from app.db.session import SessionLocal
from app.models import (
    ConnectionStatus,
    DailySummary,
    FoodLog,
    HealthConnection,
    MetricDailyRollup,
    MetricSample,
    SleepSession,
    SyncCursor,
    SyncStatus,
    User,
    UserProfile,
    WaterLog,
    Workout,
)
from app.services.app_auth import create_session_for_device
from app.services.metric_rollups import HighVolumeRecord, replace_high_volume_rollups
from app.services.nutrition_storage import save_imported_log
from app.services.scores import rebuild_derived_scores
from app.services.summaries import rebuild_daily_summaries


HISTORY_DAYS = 45
SOURCE_PLATFORM = "FITBIT"
DEVICE_ID = "verify-device-000000000000000000"
SLEEP_CYCLE = (("LIGHT", 45), ("DEEP", 20), ("LIGHT", 20), ("REM", 20), ("AWAKE", 4))
MEALS = (
    ("breakfast", 8, "Porridge with berries", 380, 14, 62, 8),
    ("lunch", 13, "Chicken and rice", 640, 45, 70, 18),
    ("dinner", 19, "Salmon and potatoes", 720, 42, 55, 34),
    ("snack", 16, "Apple", 80, None, None, None),
)
NUTRITION_DAYS = 10
FROZEN_TABLES = (
    "raw_health_records",
    "metric_samples",
    "metric_intervals",
    "metric_minute_rollups",
    "metric_hourly_rollups",
    "metric_daily_rollups",
    "sleep_sessions",
    "workouts",
    "workout_sources",
    "workout_exercises",
    "workout_sets",
    "journal_entries",
    "journal_preferences",
    "journal_completions",
    "food_logs",
    "nutrition_goals",
    "water_logs",
)


def moment(day, hour, minute=0):
    return datetime.combine(day, time(hour, minute), tzinfo=UTC)


def add_account(session):
    user = User(email="verify@example.test", first_name="Verify", last_name="Account")
    session.add(user)
    session.flush()
    account = HealthConnection(
        user_id=user.id,
        external_user_id="verify-account",
        granted_scopes=[],
        last_sync_at=datetime.now(UTC),
    )
    session.add_all([
        account,
        UserProfile(
            user_id=user.id,
            timezone="UTC",
            date_of_birth=date(1992, 5, 14),
            birth_year=1992,
            sex="male",
            height_cm=180,
            weight_kg=76,
            fitness_goal="Better sleep",
            onboarding_completed_at=datetime.now(UTC) - timedelta(days=HISTORY_DAYS),
        ),
    ])
    session.flush()
    return user, account


def add_sleep(session, user, day, generator):
    start = moment(day - timedelta(days=1), 22, generator.randint(15, 59))
    cursor = start
    minutes = {"LIGHT": 0, "DEEP": 0, "REM": 0, "AWAKE": 0}
    stages = []
    for _ in range(4):
        for stage, usual_minutes in SLEEP_CYCLE:
            duration = max(1, usual_minutes + generator.randint(-3, 5))
            end = cursor + timedelta(minutes=duration)
            stages.append({
                "type": stage, "startTime": cursor.isoformat(), "endTime": end.isoformat(),
            })
            minutes[stage] += duration
            cursor = end
    session.add(SleepSession(
        user_id=user.id,
        start_time=start,
        end_time=cursor,
        civil_date=day,
        minutes_asleep=sum(minutes.values()) - minutes["AWAKE"],
        minutes_awake=minutes["AWAKE"],
        minutes_in_sleep_period=sum(minutes.values()),
        stages_summary=[{"type": stage, "minutes": total} for stage, total in minutes.items()],
        stages=stages,
        is_main_sleep=True,
    ))


def add_sample(session, user, day, metric, value, unit, measurement_type=None):
    session.add(MetricSample(
        user_id=user.id,
        metric=metric,
        observed_at=moment(day, 6),
        civil_date=day,
        value=round(value, 2),
        unit=unit,
        source_platform=SOURCE_PLATFORM,
        measurement_type=measurement_type,
    ))


def add_daily_readings(session, user, day, generator):
    add_sample(session, user, day, "resting_heart_rate", generator.gauss(56, 1.5), "bpm")
    add_sample(
        session, user, day, "heart_rate_variability", generator.gauss(58, 5), "ms",
        measurement_type="rmssd",
    )
    add_sample(session, user, day, "oxygen_saturation", generator.uniform(95.5, 98.5), "percent")
    add_sample(
        session, user, day, "respiratory_rate", generator.gauss(14.5, 0.4), "breaths_per_min"
    )
    add_sample(
        session, user, day, "skin_temperature_variation", generator.gauss(0, 0.2), "celsius"
    )
    add_sample(session, user, day, "vo2_max", generator.gauss(46, 0.5), "ml_per_kg_min")

    steps = generator.randint(5500, 12500)
    for metric, total, unit in (
        ("steps", steps, "count"),
        ("distance", steps * 0.76, "meters"),
        ("active_calories", steps * 0.045, "kcal"),
        ("total_calories", 1750 + steps * 0.045, "kcal"),
    ):
        session.add(MetricDailyRollup(
            user_id=user.id,
            metric=metric,
            civil_date=day,
            sum_value=round(total, 1),
            sample_count=24,
            unit=unit,
        ))


def heart_rate_reading(day, observed_at, value):
    return HighVolumeRecord(
        metric="heart_rate",
        value=value,
        unit="bpm",
        source_platform=SOURCE_PLATFORM,
        source_device=None,
        civil_date=day,
        observed_at=observed_at,
    )


def resting_heart_rate(day, now, generator):
    midnight = moment(day, 0)
    minutes_recorded = min(24 * 60, int((now - midnight).total_seconds() // 60))
    return [
        heart_rate_reading(
            day,
            midnight + timedelta(minutes=minute),
            round(generator.gauss(55 if minute < 7 * 60 else 76, 4)),
        )
        for minute in range(minutes_recorded)
    ]


def add_run(session, user, day, generator):
    start = moment(day, 7)
    minutes = generator.randint(28, 45)
    session.add(Workout(
        user_id=user.id,
        workout_type="running",
        start_time=start,
        end_time=start + timedelta(minutes=minutes),
        civil_date=day,
        duration_seconds=minutes * 60,
        raw_summary={},
    ))
    return [
        heart_rate_reading(
            day,
            start + timedelta(minutes=minute, seconds=30),
            round(generator.gauss(148, 6), 2),
        )
        for minute in range(minutes + 1)
    ]


def add_nutrition(session, user, account, day, now):
    def save(model, name, hour, values):
        logged_at = moment(day, hour)
        if logged_at <= now:
            save_imported_log(
                session, model, user_id=user.id, log_id=f"{day}-{name}", source_name="Fitbit",
                connection_id=account.id, values={"entry_date": day, "logged_at": logged_at, **values},
            )

    for meal, hour, name, calories, protein, carbs, fat in MEALS:
        save(FoodLog, meal, hour, {
            "name": name, "meal": meal, "calories_kcal": calories + day.day * 5,
            "protein_g": protein, "carbs_g": carbs, "fat_g": fat,
        })
    for hour in (9, 12, 17):
        save(WaterLog, f"water-{hour}", hour, {"amount_ml": 350})


def create_test_account(session):
    generator = random.Random(7)
    user, account = add_account(session)
    now = datetime.now(UTC)
    today = now.date()
    first_day = today - timedelta(days=HISTORY_DAYS - 1)
    for offset in range(HISTORY_DAYS):
        day = first_day + timedelta(days=offset)
        add_sleep(session, user, day, generator)
        add_daily_readings(session, user, day, generator)
        heart_rate = resting_heart_rate(day, now, generator)
        if offset % 3 == 0 and day != today:
            heart_rate += add_run(session, user, day, generator)
        replace_high_volume_rollups(
            session,
            account=account,
            metric="heart_rate",
            records=heart_rate,
            range_start=moment(day, 0),
            range_end=min(now, moment(day, 0) + timedelta(days=1)),
        )
        if offset >= HISTORY_DAYS - NUTRITION_DAYS and offset != HISTORY_DAYS - 4:
            add_nutrition(session, user, account, day, now)
    session.flush()
    rebuild_daily_summaries(session, user_id=user.id, start=first_day, end=today)
    rebuild_derived_scores(session, user_id=user.id, start=first_day, end=today)
    session.commit()
    return user.id


def find_real_account(session):
    days_recorded = func.count(DailySummary.id)
    user_id = session.scalar(
        select(HealthConnection.user_id)
        .join(DailySummary, DailySummary.user_id == HealthConnection.user_id)
        .where(
            HealthConnection.provider == "google_health",
            HealthConnection.status == ConnectionStatus.connected,
        )
        .group_by(HealthConnection.user_id)
        .order_by(days_recorded.desc())
        .limit(1)
    )
    if user_id is None:
        raise SystemExit("The copy has no connected Google account with data")
    return user_id


def pause_syncing(session, user_id):
    session.execute(update(HealthConnection).where(HealthConnection.user_id == user_id).values(
        last_sync_at=datetime.now(UTC), sync_started_at=None, last_error=None,
    ))
    session.execute(update(SyncCursor).values(
        status=SyncStatus.succeeded,
        last_successful_end=datetime.now(UTC).date() + timedelta(days=1),
        last_error=None,
    ))


def freeze_raw_values(session):
    session.execute(text("""
        CREATE FUNCTION reject_raw_change() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'raw values in the real copy are frozen: % on %', TG_OP, TG_TABLE_NAME;
        END $$
    """))
    for name in FROZEN_TABLES:
        session.execute(text(
            f"CREATE TRIGGER freeze_rows BEFORE INSERT OR UPDATE OR DELETE ON {name} "
            "FOR EACH ROW EXECUTE FUNCTION reject_raw_change()"
        ))
        session.execute(text(
            f"CREATE TRIGGER freeze_table BEFORE TRUNCATE ON {name} "
            "FOR EACH STATEMENT EXECUTE FUNCTION reject_raw_change()"
        ))


def open_real_copy(session):
    user_id = find_real_account(session)
    pause_syncing(session, user_id)
    freeze_raw_values(session)
    session.commit()
    return user_id


def strip_secrets(session):
    session.execute(update(HealthConnection.__table__).values(encrypted_refresh_token=None))
    entries = table(
        "journal_entries",
        column("id"),
        column("response", SealedJSON),
        column("normalized", SealedJSON),
    )
    for entry in session.execute(select(entries)).all():
        session.execute(update(entries).where(entries.c.id == entry.id).values(
            response=entry.response, normalized=entry.normalized,
        ))
    session.commit()


def write_session(session, user_id, app_user_id, path):
    tokens = create_session_for_device(session, user_id=user_id, device_id=DEVICE_ID)
    path.write_text(json.dumps({
        "access_token": tokens.access_token, "user_id": user_id, "app_user_id": app_user_id,
    }))
    path.chmod(0o600)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("test", "real", "strip-secrets"))
    parser.add_argument("session_file", type=Path, nargs="?")
    options = parser.parse_args()
    with SessionLocal() as session:
        if options.action == "strip-secrets":
            strip_secrets(session)
        elif options.action == "test":
            user_id = create_test_account(session)
            write_session(session, user_id, user_id, options.session_file)
        else:
            user_id = open_real_copy(session)
            write_session(session, user_id, "verify-real-copy", options.session_file)


if __name__ == "__main__":
    main()
