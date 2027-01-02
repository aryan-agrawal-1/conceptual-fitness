from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta
from uuid import uuid4

import pytest
from sqlalchemy import select

from app.core.security import utcnow
from app.models import DailyBaseline, DailyScore, MetricSample, Workout
from app.services.scores import rebuild_derived_scores
from tests.behaviour_helpers import entry, night
from tests.health_data import moment


HISTORY_DAYS = 45


def days_ago(count: int) -> date:
    return utcnow().date() - timedelta(days=count)


@pytest.fixture
def user(session, make_user):
    user = make_user(profile={"timezone": "UTC", "birth_year": 1992, "sleep_target_minutes": 420})
    for count in range(HISTORY_DAYS, 0, -1):
        session.add_all(night(user, days_ago(count), resting_heart_rate=55 + count % 7 * 0.5,
                              hrv=60 + count % 5, minutes_asleep=450))
        start = moment(days_ago(count), 12)
        session.add(Workout(
            user_id=user.id, workout_type="running", start_time=start, end_time=start + timedelta(minutes=30),
            civil_date=start.date(), duration_seconds=1800, session_rpe=4 + count % 3, raw_summary={},
        ))
        session.add_all(MetricSample(
            user_id=user.id, metric="heart_rate", observed_at=start + timedelta(minutes=minute),
            civil_date=start.date(), value=130 + count % 4 * 5, unit="bpm",
        ) for minute in range(31))
    session.commit()
    rebuild_derived_scores(session, user_id=user.id, start=days_ago(HISTORY_DAYS), end=days_ago(0))
    session.commit()
    return user


@pytest.fixture
def log(user, signed_in):
    client = signed_in(user)
    sent = 0

    def send(*answers: tuple[int, str, bool | None], preferences: dict[str, bool] | None = None) -> dict:
        nonlocal sent
        sent += 1
        now = (utcnow() + timedelta(seconds=sent)).isoformat()
        stamp = {"edited_at": now}
        response = client.post("/journal/sync", json={
            "preferences": [
                {"key": key, "value": value, "mutation_id": str(uuid4()), **stamp}
                for key, value in (preferences or {"opt_in:symptoms": True, "opt_in:substances": True}).items()
            ],
            "entries": [
                {
                    "journal_date": days_ago(count).isoformat(), "behaviour_id": item,
                    "mutation_id": str(uuid4()), "deleted": value is None, **stamp,
                    "response": None if value is None else {
                        "journal_date": days_ago(count).isoformat(), "timezone": "UTC", "recorded_at": now,
                        "behaviour_id": item, "answer": {"type": "boolean", "value": value},
                    },
                }
                for count, item, value in answers
            ],
        })
        assert response.status_code == 200, response.text
        return response.json()

    return send


@pytest.fixture
def readiness(session, user):
    def read(count: int | None = None):
        session.expire_all()
        scores = {score.score_date: score for score in session.scalars(select(DailyScore).where(
            DailyScore.user_id == user.id, DailyScore.score_type == "readiness",
        ))}
        if count is not None:
            return scores[days_ago(count)]
        return {day: (score.value, score.computed_at) for day, score in scores.items()}

    return read


@pytest.fixture
def baseline(session, user):
    def read(count: int) -> DailyBaseline:
        session.expire_all()
        return session.scalar(select(DailyBaseline).where(
            DailyBaseline.user_id == user.id, DailyBaseline.metric == "resting_heart_rate",
            DailyBaseline.baseline_date == days_ago(count),
        ))

    return read


def ill_days(baseline: DailyBaseline) -> set[str]:
    return {item["date"] for item in baseline.exclusions if item["reason"] == "illness"}


@pytest.mark.parametrize("item", ["fever", "feeling_unwell"])
def test_illness_logged_today_caps_today_and_leaves_yesterday_out_of_the_baseline(
    log, readiness, baseline, item
) -> None:
    before = readiness()
    assert before[days_ago(0)][0] > 40

    assert log((0, item, True))["scores_changed"] is True

    today = readiness(0)
    assert today.value == 40
    assert today.reasons[0]["message"] == "You logged feeling ill, so readiness is limited to 40."
    assert ill_days(baseline(0)) == {days_ago(1).isoformat()}
    after = readiness()
    assert {day for day in before if before[day] != after[day]} == {days_ago(0)}


def test_illness_logged_for_yesterday_caps_today_until_today_is_answered(log, readiness, baseline) -> None:
    normal = readiness(0).value
    log((1, "fever", True))
    assert readiness(1).value == 40
    assert readiness(0).value == 40
    assert "until you log how you feel today" in readiness(0).reasons[0]["message"]

    log((0, "feeling_unwell", False))
    assert readiness(1).value == 40
    assert readiness(0).value == pytest.approx(normal, abs=3)
    assert ill_days(baseline(0)) == {days_ago(1).isoformat(), days_ago(2).isoformat()}

    log((0, "fever", True))
    assert readiness(0).value == 40


def test_late_illness_changes_its_own_day_and_today_but_nothing_between(
    session, user, log, readiness, baseline
) -> None:
    before = readiness()
    baseline_between = baseline(5).median_value, baseline(5).valid_day_count
    log((10, "fever", True), (9, "fever", True))

    after = readiness()
    assert {day for day in before if before[day] != after[day]} == {days_ago(10), days_ago(9), days_ago(0)}
    assert after[days_ago(10)][0] == after[days_ago(9)][0] == 40
    assert after[days_ago(0)][0] > 40
    assert ill_days(baseline(0)) == {days_ago(count).isoformat() for count in (9, 10, 11)}

    rebuild_derived_scores(session, user_id=user.id, start=days_ago(12), end=days_ago(0))
    session.commit()
    rebuilt = readiness()
    assert {day: value for day, (value, _) in rebuilt.items()} == {
        day: value for day, (value, _) in after.items()
    }
    assert (baseline(5).median_value, baseline(5).valid_day_count) == baseline_between


def test_feeling_unwell_after_a_substance_is_not_illness_unless_there_is_a_fever(
    log, readiness, baseline
) -> None:
    normal = readiness(0).value
    result = log((1, "alcohol", True), (0, "feeling_unwell", True))
    assert result["scores_changed"] is False
    assert readiness(0).value == normal
    assert ill_days(baseline(0)) == set()

    log((1, "alcohol", False))
    assert readiness(0).value == 40
    log((1, "alcohol", True))
    assert readiness(0).value == normal
    log((0, "fever", True))
    assert readiness(0).value == 40


def test_removing_or_turning_off_the_answer_lifts_the_cap(log, readiness, baseline) -> None:
    normal = readiness(0).value
    log((0, "fever", True))
    log((0, "fever", None))
    assert readiness(0).value == normal
    assert ill_days(baseline(0)) == set()

    log((0, "feeling_unwell", True))
    log(preferences={"pin:fever": False})
    assert readiness(0).value == 40
    log(preferences={"opt_in:symptoms": False})
    assert readiness(0).value == normal


def test_turning_symptoms_off_and_on_updates_past_ill_days(log, readiness) -> None:
    normal = readiness(1).value
    log((1, "fever", True))
    log(preferences={"opt_in:symptoms": False})
    assert readiness(1).value == normal
    log(preferences={"opt_in:symptoms": True})
    assert readiness(1).value == 40


def test_answering_a_past_day_replaces_the_carried_over_reason(session, user, log, readiness) -> None:
    session.add(entry(user, days_ago(2), "fever", True))
    session.commit()
    rebuild_derived_scores(session, user_id=user.id, start=days_ago(2), end=days_ago(0))
    session.commit()
    assert "until you log how you feel today" in readiness(1).reasons[0]["message"]

    log((1, "fever", True))
    assert readiness(1).reasons[0]["message"] == "You logged feeling ill, so readiness is limited to 40."


def test_other_answers_do_not_touch_scores(log, readiness) -> None:
    before = readiness()
    result = log((0, "feeling_unwell", False), (0, "travel", True), (1, "fever", False), (1, "alcohol", True))
    assert result["scores_changed"] is False
    assert readiness() == before


def test_illness_before_any_scores_exist_only_saves_the_answer(session, make_user, signed_in) -> None:
    user = make_user(profile={"timezone": "UTC"})
    session.add(entry(user, days_ago(0), "feeling_unwell", False))
    session.commit()
    now = datetime.combine(days_ago(0), time(), tzinfo=UTC).isoformat()
    result = signed_in(user).post("/journal/sync", json={"preferences": [
        {"key": "opt_in:symptoms", "value": True, "mutation_id": str(uuid4()), "edited_at": now},
    ]})
    assert result.json()["scores_changed"] is False
    assert session.scalar(select(DailyScore)) is None


def test_a_failure_logs_no_health_data(log, monkeypatch, caplog) -> None:
    def fail(*args, **kwargs):
        raise RuntimeError("fever")

    monkeypatch.setattr("app.services.journal_storage.rebuild_after_illness_change", fail)
    with pytest.raises(AssertionError):
        log((0, "fever", True))
    assert "Journal sync failed" in caplog.text
    assert "fever" not in caplog.text
