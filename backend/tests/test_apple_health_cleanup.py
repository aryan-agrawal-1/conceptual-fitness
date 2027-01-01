from __future__ import annotations

from datetime import date, timedelta

import pytest
from sqlalchemy import select, update

from app.core.security import utcnow
from app.models import (
    ConnectionStatus,
    DailyScore,
    DailySummary,
    DeviceSyncProgress,
    HealthConnection,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricMinuteRollup,
    MetricSample,
    RawHealthRecord,
    SyncStatus,
)
from app.services import apple_health_cleanup
from app.services.apple_health_cleanup import IMPORTED_TYPES, cleanup_apple_health_samples
from app.tasks import sync as sync_tasks
from tests.test_apple_health_mapping import OXYGEN, PHONE, reading, upload
from tests.test_apple_watch_strain import (
    ACTIVE_ENERGY,
    BASAL_ENERGY,
    HEART_RATE,
    STEPS,
    WORKOUT,
    amount,
    athlete,
    heart_rates,
    workout,
)
from tests.test_device_uploads import batch, post_batch, rebuilds  # noqa: F401

pytestmark = pytest.mark.usefixtures("rebuilds")

OLD_DAY = date(2026, 11, 9)
TODAY = date(2026, 11, 13)


@pytest.fixture(autouse=True)
def today(monkeypatch):
    monkeypatch.setattr(apple_health_cleanup, "local_date_for_profile", lambda profile: TODAY)


def finish_import(session, user) -> None:
    connection = session.scalar(select(HealthConnection).where(HealthConnection.user_id == user.id))
    session.query(DeviceSyncProgress).delete()
    session.add_all(
        DeviceSyncProgress(
            connection_id=connection.id, data_type=data_type, phase=phase, status=SyncStatus.succeeded
        )
        for data_type in IMPORTED_TYPES
        for phase in ("current", "historical")
    )
    session.commit()


def received_days_ago(session, days: int = 3) -> None:
    session.execute(update(RawHealthRecord).values(updated_at=utcnow() - timedelta(days=days)))
    session.commit()


def day_samples(day: date) -> dict[str, list[dict]]:
    def energy(name: str, value: float) -> list[dict]:
        return [amount(f"{name}{day}-{hour}", f"{day}T{hour:02d}:10:00+00:00", 5, value, "kcal") for hour in (7, 9)]

    return {
        HEART_RATE: heart_rates(f"hr{day}", f"{day}T07:00:00+00:00", 30, 5, 160),
        STEPS: [
            amount(f"S{day}-{minute}", f"{day}T07:{minute:02d}:00+00:00", 1, 100, "count") for minute in range(30)
        ],
        ACTIVE_ENERGY: energy("A", 80),
        BASAL_ENERGY: energy("B", 20),
        WORKOUT: [workout(f"W{day}", f"{day}T07:00:00+00:00", 30, "running")],
    }


def upload_all(client, samples: dict[str, list[dict]]) -> None:
    for data_type, items in samples.items():
        upload(client, data_type, items)


def rebuild(session, user, start: date = OLD_DAY, end: date = TODAY) -> None:
    sync_tasks.rebuild_scores(user.id, start.isoformat(), end.isoformat())
    session.expire_all()


def raw_counts(session, day: date) -> dict[str, int]:
    counts: dict[str, int] = {}
    for data_type in session.scalars(select(RawHealthRecord.data_type).where(RawHealthRecord.civil_date == day)):
        counts[data_type] = counts.get(data_type, 0) + 1
    return counts


def saved_day(session, day: date) -> dict:
    session.expire_all()
    summary = session.scalar(select(DailySummary).where(DailySummary.summary_date == day))
    strain = session.scalar(
        select(DailyScore).where(DailyScore.score_type == "strain", DailyScore.score_date == day)
    )
    rollups = session.scalars(select(MetricDailyRollup).where(MetricDailyRollup.civil_date == day))
    return {
        "summary": (summary.steps, summary.active_calories, summary.total_calories, summary.workout_count),
        "strain": (strain.value, strain.components),
        "rollups": {item.metric: (item.sum_value, item.sample_count, item.max_value) for item in rollups},
        "hours": {
            (item.metric, item.bucket_start): item.sum_value
            for item in session.scalars(select(MetricHourlyRollup).where(MetricHourlyRollup.civil_date == day))
        },
    }


def cleaned_day(session):
    client, user = athlete(session)
    upload_all(client, day_samples(OLD_DAY))
    upload_all(client, day_samples(TODAY))
    rebuild(session, user)
    finish_import(session, user)
    received_days_ago(session)
    before = saved_day(session, OLD_DAY)
    assert before["summary"] == (3000, 160, 200, 1)
    assert before["strain"][0] > 0
    assert cleanup_apple_health_samples(session) == 360 + 30 + 2 + 2
    return client, user, before


def test_cleanup_deletes_old_samples_and_changes_no_result(session) -> None:
    _, user, before = cleaned_day(session)

    assert raw_counts(session, OLD_DAY) == {WORKOUT: 1}
    assert len(raw_counts(session, TODAY)) == 5
    assert saved_day(session, OLD_DAY) == before

    rebuild(session, user)

    assert saved_day(session, OLD_DAY) == before
    assert cleanup_apple_health_samples(session) == 0


def test_fitbit_and_apple_samples_expire_on_the_same_day(session) -> None:
    client, user = athlete(session)
    for age in (2, 3):
        upload(client, STEPS, day_samples(TODAY - timedelta(days=age))[STEPS])
    upload(client, STEPS, day_samples(TODAY)[STEPS])
    finish_import(session, user)
    received_days_ago(session)

    cleanup_apple_health_samples(session)

    days = set(session.scalars(select(RawHealthRecord.civil_date)))
    assert days == {TODAY - timedelta(days=2), TODAY}


@pytest.mark.parametrize("missing", [(WORKOUT, "historical"), (BASAL_ENERGY, "current")])
def test_cleanup_waits_for_the_whole_import(session, missing) -> None:
    client, user = athlete(session)
    upload_all(client, day_samples(OLD_DAY) | {STEPS: day_samples(OLD_DAY)[STEPS] + day_samples(TODAY)[STEPS]})
    finish_import(session, user)
    received_days_ago(session)
    data_type, phase = missing
    session.execute(
        update(DeviceSyncProgress)
        .where(DeviceSyncProgress.data_type == data_type, DeviceSyncProgress.phase == phase)
        .values(status=SyncStatus.running)
    )
    session.commit()

    assert cleanup_apple_health_samples(session) == 0


def test_recently_received_samples_wait_for_the_types_uploaded_after_them(session) -> None:
    client, user = athlete(session)
    upload_all(client, day_samples(OLD_DAY))
    upload_all(client, day_samples(TODAY))
    finish_import(session, user)

    assert cleanup_apple_health_samples(session) == 0


def test_a_half_uploaded_day_is_completed_after_a_gap_in_syncing(session) -> None:
    client, user = athlete(session)
    steps = day_samples(OLD_DAY)[STEPS]
    upload(client, STEPS, steps[:10])
    upload(client, STEPS, [amount("P", "2026-11-13T08:00:00+00:00", 1, 50, "count") | {"source": PHONE}])
    upload(client, HEART_RATE, day_samples(TODAY)[HEART_RATE])
    finish_import(session, user)
    received_days_ago(session)
    assert cleanup_apple_health_samples(session) == 0

    upload(client, STEPS, steps[10:] + day_samples(TODAY)[STEPS])
    rebuild(session, user)

    assert saved_day(session, OLD_DAY)["summary"][0] == 3000


def test_days_are_summarised_before_deletion_when_their_rebuild_was_lost(session) -> None:
    client, user = athlete(session)
    upload_all(client, day_samples(OLD_DAY))
    upload_all(client, day_samples(TODAY))
    finish_import(session, user)
    received_days_ago(session)

    assert cleanup_apple_health_samples(session) > 0

    saved = saved_day(session, OLD_DAY)
    assert saved["summary"] == (3000, 160, 200, 1)
    assert saved["strain"][0] > 0


def test_a_late_sample_cannot_replace_a_cleaned_day(session) -> None:
    client, user, before = cleaned_day(session)
    upload(client, BASAL_ENERGY, [amount("late", f"{OLD_DAY}T20:00:00+00:00", 5, 3, "kcal")])
    upload(client, HEART_RATE, heart_rates("late", f"{OLD_DAY}T20:00:00+00:00", 2, 60, 90))

    rebuild(session, user)
    assert saved_day(session, OLD_DAY) == before

    received_days_ago(session)
    assert cleanup_apple_health_samples(session) == 3
    rebuild(session, user)
    assert saved_day(session, OLD_DAY) == before


def test_samples_uploaded_again_after_a_reinstall_give_the_same_day_and_expire_again(session) -> None:
    client, user, before = cleaned_day(session)

    for data_type, items in day_samples(OLD_DAY).items():
        upload(client, data_type, items)
        rebuild(session, user)
        assert saved_day(session, OLD_DAY) == before

    finish_import(session, user)
    received_days_ago(session)
    assert cleanup_apple_health_samples(session) == 394
    assert saved_day(session, OLD_DAY) == before


def test_deleting_a_cleaned_sample_in_apple_health_keeps_the_day(session) -> None:
    client, user, before = cleaned_day(session)

    response = post_batch(client, batch(data_type=STEPS, deleted_ids=[f"S{OLD_DAY}-0"], final=True))
    rebuild(session, user)

    assert response["deleted"] == 0
    assert saved_day(session, OLD_DAY) == before


def test_days_around_a_cleaned_day_are_still_recalculated(session) -> None:
    client, user, before = cleaned_day(session)
    day_before, day_after = OLD_DAY - timedelta(days=1), OLD_DAY + timedelta(days=1)
    upload(client, STEPS, day_samples(day_before)[STEPS] + day_samples(day_after)[STEPS])

    rebuild(session, user, start=day_before)

    assert saved_day(session, day_before)["summary"][0] == 3000
    assert saved_day(session, day_after)["summary"][0] == 3000
    assert saved_day(session, OLD_DAY) == before


def test_totals_survive_after_the_minutes_and_hours_expire(session) -> None:
    client, user, before = cleaned_day(session)
    for model in (MetricMinuteRollup, MetricHourlyRollup):
        session.query(model).where(model.civil_date == OLD_DAY).delete()
    session.commit()
    upload(client, STEPS, [amount("late", f"{OLD_DAY}T20:00:00+00:00", 1, 5, "count")])

    rebuild(session, user)

    saved = saved_day(session, OLD_DAY)
    assert (saved["summary"], saved["rollups"]) == (before["summary"], before["rollups"])
    assert saved["strain"][0] == before["strain"][0]


def test_nightly_readings_are_kept(session) -> None:
    client, user = athlete(session)
    upload(client, OXYGEN, [reading("O1", f"{OLD_DAY}T02:00:00+00:00", 0.96, "%")])
    finish_import(session, user)
    received_days_ago(session)

    assert cleanup_apple_health_samples(session) == 0
    assert len(session.scalars(select(MetricSample)).all()) == 1


def test_phone_samples_expire_even_when_the_watch_is_no_longer_worn(session) -> None:
    client, user = athlete(session)
    upload(client, STEPS, [amount("P", f"{OLD_DAY}T08:00:00+00:00", 1, 50, "count") | {"source": PHONE}])
    finish_import(session, user)
    received_days_ago(session)

    assert cleanup_apple_health_samples(session) == 1


def test_leftover_samples_do_not_replace_fitbit_days_after_a_switch(session) -> None:
    client, user = athlete(session)
    upload(client, STEPS, day_samples(OLD_DAY)[STEPS] + day_samples(TODAY)[STEPS])
    finish_import(session, user)
    received_days_ago(session)
    session.execute(update(HealthConnection).values(status=ConnectionStatus.disconnected))
    session.add(
        MetricDailyRollup(
            user_id=user.id, metric="steps", civil_date=OLD_DAY, sum_value=8000, sample_count=24, unit="count"
        )
    )
    session.commit()

    assert cleanup_apple_health_samples(session) == 30
    session.expire_all()
    assert session.scalar(select(MetricDailyRollup.sum_value)) == 8000


def test_one_failing_account_does_not_stop_the_others(session, monkeypatch) -> None:
    client, user = athlete(session)
    upload(client, STEPS, day_samples(OLD_DAY)[STEPS] + day_samples(TODAY)[STEPS])
    finish_import(session, user)
    received_days_ago(session)

    def fail(*args, **kwargs):
        raise RuntimeError("rebuild failed")

    monkeypatch.setattr(apple_health_cleanup, "rebuild_from_apple_health", fail)

    assert cleanup_apple_health_samples(session) == 0
    assert raw_counts(session, OLD_DAY) == {STEPS: 30}


def test_the_hourly_task_runs_the_cleanup(session) -> None:
    client, user = athlete(session)
    upload(client, STEPS, day_samples(OLD_DAY)[STEPS] + day_samples(TODAY)[STEPS])
    finish_import(session, user)
    received_days_ago(session)

    assert sync_tasks.sync_all_connected_accounts()["cleanup"]["apple_health_samples"] == 30
