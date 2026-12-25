from __future__ import annotations

from datetime import timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.main import app
from app.models import (
    BehaviourAnalysisResult,
    BehaviourAnalysisRun,
    BehaviourExperiment,
    BehaviourPatternView,
    JournalState,
    User,
)
from app.services import behaviour_analysis
from app.services.account_export import category_specs
from app.services.behaviour_analysis import needs_run, run_analysis
from tests.behaviour_helpers import TODAY, preference, seed
from tests.test_journal_sync import edit, pref


@pytest.fixture
def user(session, make_user) -> User:
    user = make_user("patterns@example.com", profile={"timezone": "UTC"})
    session.add(JournalState(user_id=user.id, revision=1, analysis_revision=1))
    session.commit()
    return user


@pytest.fixture
def client(user, signed_in) -> TestClient:
    return signed_in(user)


@pytest.fixture
def analyse(session, user):
    def run() -> BehaviourAnalysisRun:
        return run_analysis(session, user.id, trigger="edit", today=TODAY)

    return run


def alcohol_result(session, run: BehaviourAnalysisRun) -> BehaviourAnalysisResult:
    return session.scalars(
        select(BehaviourAnalysisResult).where(
            BehaviourAnalysisResult.run_id == run.id,
            BehaviourAnalysisResult.pair_id == "alcohol:rhr:d1",
        )
    ).one()


def test_first_run_is_a_checkpoint_and_later_runs_carry_its_stages(session, user, analyse) -> None:
    seed(session, user)
    first = analyse()
    assert (first.trigger, first.checkpoint_day, first.status) == ("checkpoint", 30, "completed")
    assert first.window_end == TODAY - timedelta(days=1)
    stored = alcohol_result(session, first)
    assert stored.stage in ("preliminary", "possible")
    assert stored.estimates and stored.q_value is not None
    assert stored.included_dates and stored.checks["model"]["columns"][0] == "intercept"
    second = analyse()
    assert (second.trigger, second.checkpoint_day) == ("edit", 30)
    carried = alcohol_result(session, second)
    assert carried.stage == stored.stage


def test_refresh_schedule_follows_edits_weeks_and_checkpoints(session, user, analyse) -> None:
    seed(session, user)
    assert needs_run(session, user.id, TODAY) == "edit"
    analyse()
    assert needs_run(session, user.id, TODAY) is None
    assert needs_run(session, user.id, TODAY + timedelta(days=9)) == "weekly"
    assert needs_run(session, user.id, TODAY + timedelta(days=15)) == "checkpoint"
    session.get(JournalState, user.id).analysis_revision += 1
    session.commit()
    assert needs_run(session, user.id, TODAY) == "edit"


def findings(body: dict) -> list[dict]:
    return [finding for story in body["stories"] for finding in story["findings"]]


def test_patterns_endpoint_states_holds_and_hides_turned_off_inputs(
    session, user, client, analyse
) -> None:
    assert TestClient(app).get("/insights/patterns").status_code == 401
    assert client.get("/insights/patterns").json() == dict(
        status="not_started", run=None, stories=[], new_findings=0,
        general_note="Patterns are observations from your own data, not medical advice.")
    seed(session, user)
    analyse()
    body = client.get("/insights/patterns").json()
    assert body["status"] == "ready" and body["run"]["current"] is True
    assert body["run"]["next_checkpoint_day"] == 60
    medication = next(item for item in findings(body) if item["pair_id"] == "usual_medication:rhr:d1")
    assert medication["state"] != "held"
    medication_story = next(story for story in body["stories"] if story["input_id"] == "usual_medication")
    assert "Do not start, stop or change a medication" in medication_story["safety_note"]
    assert body["run"]["algorithm_version"] == "behaviour_engine_v3"
    assert body["run"]["safety_version"] == "behaviour_safety_v1"
    alcohol = next(story for story in body["stories"] if story["input_id"] == "alcohol")
    assert alcohol["state"] in ("early_signal", "possible") and alcohol["unseen"] is True
    assert body["new_findings"] >= 1
    session.add(preference(user, "pin:alcohol", False, revision=2))
    session.commit()
    body = client.get("/insights/patterns").json()
    assert not any(story["input_id"] == "alcohol" for story in body["stories"])
    assert "alcohol" not in str(body).lower()


def test_seen_patterns_are_recorded_once_and_only_for_findings(
    session, user, client, analyse
) -> None:
    assert client.post("/insights/patterns/seen", json={"patterns": []}).json() == dict(recorded=0)
    seed(session, user)
    analyse()
    body = client.get("/insights/patterns").json()
    keys = [dict(pair_id=item["pair_id"], stratum=item["stratum"]) for item in findings(body)]
    shown = [item for item in findings(body) if item["unseen"]]
    first = client.post("/insights/patterns/seen", json={"patterns": keys}).json()
    assert first == dict(recorded=len(shown))
    assert client.post("/insights/patterns/seen", json={"patterns": keys}).json() == dict(recorded=0)
    body = client.get("/insights/patterns").json()
    assert body["new_findings"] == 0 and not any(item["unseen"] for item in findings(body))
    views = session.scalars(select(BehaviourPatternView)).all()
    assert {view.pair_id for view in views} == {item["pair_id"] for item in shown}


def test_confidence_does_not_rise_after_a_pattern_was_seen(session, user, analyse) -> None:
    seed(session, user, days=75)
    session.add(BehaviourPatternView(user_id=user.id, pair_id="alcohol:rhr:d1", stratum="all",
                                     stage_when_seen="preliminary", checkpoint_day=30))
    session.commit()
    run = analyse()
    stored = alcohol_result(session, run)
    assert stored.stage == "preliminary" and "capped_after_seen" in stored.labels


def test_failed_runs_are_recorded_without_losing_the_last_good_result(
    session, user, client, analyse, monkeypatch
) -> None:
    seed(session, user)
    analyse()

    def broken(*args, **kwargs):
        raise RuntimeError("boom")

    monkeypatch.setattr(behaviour_analysis, "analyse", broken)
    with pytest.raises(RuntimeError, match="boom"):
        analyse()
    body = client.get("/insights/patterns").json()
    assert body["status"] == "ready" and body["run"]["last_attempt_failed"] is True
    failed = session.scalars(select(BehaviourAnalysisRun).where(
        BehaviourAnalysisRun.status == "failed")).one()
    assert failed.error_code == "analysis_error"


def test_sync_queues_analysis_for_inputs_and_private_switches_only(
    user, client, queued_analyses
) -> None:
    client.post("/journal/sync", json={"preferences": [pref("opt_in:reflection", True)]})
    client.post("/journal/sync", json={"entries": [
        edit("daily_note", value={"type": "text", "value": "private"})]})
    assert queued_analyses == []
    client.post("/journal/sync", json={"entries": [
        edit("mood", value={"type": "rating", "value": 4})]})
    assert queued_analyses == [(user.id, "edit")]
    client.post("/journal/sync", json={"preferences": [pref("opt_in:substances", True)]})
    client.post("/journal/sync", json={"preferences": [
        dict(pref("pin:alcohol", False), edited_at="2026-10-25T13:00:00Z")]})
    assert queued_analyses[1:] == [(user.id, "edit"), (user.id, "edit")]


def test_results_and_experiments_are_exported() -> None:
    models = {spec.model for spec in category_specs("derived_insights")}
    assert {
        BehaviourAnalysisRun, BehaviourAnalysisResult, BehaviourPatternView, BehaviourExperiment
    } <= models
