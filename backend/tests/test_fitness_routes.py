from __future__ import annotations

from contextlib import contextmanager
from datetime import UTC, datetime, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import event, select

from app.api.routes import fitness as fitness_routes
from app.db.session import engine
from app.models import (
    DailyScore,
    DailySummary,
    ExerciseCatalogItem,
    HealthConnection,
    RawHealthRecord,
    User,
    Workout,
    WorkoutSource,
)
from app.services.workout_records import normalize_provider_workout


START = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)


@pytest.fixture
def user(make_user) -> User:
    return make_user(profile={"timezone": "Europe/London"})


@pytest.fixture
def other_client(make_user, signed_in) -> TestClient:
    return signed_in(make_user(profile={"timezone": "Europe/London"}))


@pytest.fixture
def client(user, signed_in) -> TestClient:
    return signed_in(user)


@pytest.fixture
def item(session) -> ExerciseCatalogItem:
    item = ExerciseCatalogItem(
        external_id="Barbell_Bench_Press_-_Medium_Grip",
        source="free-exercise-db",
        source_version="test",
        name="Barbell Bench Press",
        aliases=["Bench Press"],
        instructions=["Lower the bar with control."],
        media=[],
        equipment="barbell",
        category="strength",
        movement_pattern="horizontal_push",
        primary_muscles=["chest"],
        secondary_muscles=["triceps", "shoulders"],
        measurement_schema="reps_load",
        default_rest_seconds=150,
        is_curated=True,
    )
    session.add(item)
    session.commit()
    return item


@pytest.fixture
def payload(item) -> dict:
    return {**_workout_payload(item), "editor_id": "phone-editor"}


def _provider_workout(
    session, user, source_record_id: str, *, workout_type: str, minutes: int
) -> Workout:
    times = {"start_time": START, "end_time": START + timedelta(minutes=minutes)}
    workout = Workout(
        user_id=user.id,
        workout_type=workout_type,
        civil_date=START.date(),
        duration_seconds=minutes * 60,
        origin="wearable",
        status="completed",
        raw_summary={},
        **times,
    )
    session.add(workout)
    session.flush()
    session.add(
        WorkoutSource(
            user_id=user.id,
            workout_id=workout.id,
            provider="google_health",
            source_record_id=source_record_id,
            payload={},
            **times,
        )
    )
    session.commit()
    return workout


def _strain_score(session, user) -> DailyScore:
    return session.scalar(select(DailyScore).where(
        DailyScore.user_id == user.id,
        DailyScore.score_date == START.date(),
        DailyScore.score_type == "strain",
    ))


def _workout_payload(item: ExerciseCatalogItem, *, client_id: str = "client-workout-0001") -> dict:
    return {
        "client_id": client_id,
        "workout_type": "strength",
        "start_time": START.isoformat(),
        "end_time": (START + timedelta(hours=1)).isoformat(),
        "timezone": "Europe/London",
        "status": "completed",
        "notes": "Felt good",
        "session_rpe": 7,
        "exercises": [
            {
                "exercise_id": item.id,
                "name": item.name,
                "measurement_schema": "reps_load",
                "sets": [
                    {
                        "status": "completed",
                        "reps": 8,
                        "load_value": 60,
                        "load_unit": "kg",
                        "load_per_implement": 30,
                        "implement_count": 2,
                        "side_count": 1,
                        "rir": 2,
                    },
                    {
                        "status": "planned",
                        "reps": 8,
                        "load_value": 60,
                        "load_unit": "kg",
                    },
                ],
            }
        ],
    }


@contextmanager
def _counted_queries():
    statements = []

    def record(connection, cursor, statement, parameters, context, executemany):
        statements.append(statement)

    event.listen(engine, "after_cursor_execute", record)
    try:
        yield statements
    finally:
        event.remove(engine, "after_cursor_execute", record)


def _logged_workout(client, item, client_id, *, start, sets, minutes=60, workout_type="strength"):
    payload = _workout_payload(item, client_id=client_id)
    payload["workout_type"] = workout_type
    payload["start_time"] = start.isoformat()
    payload["end_time"] = (start + timedelta(minutes=minutes)).isoformat()
    payload["exercises"][0]["sets"] = sets
    response = client.post("/fitness/workouts", json=payload)
    assert response.status_code == 201
    return response.json()


def test_custom_exercise_is_private_and_searchable(item, client, other_client) -> None:

    response = client.post(
        "/fitness/exercises",
        json={
            "name": "My Cable Press",
            "measurement_schema": "reps_load",
            "equipment": "cable",
            "primary_muscles": ["chest"],
            "is_unilateral": True,
        },
    )

    assert response.status_code == 201
    exercise_id = response.json()["id"]
    assert response.json()["is_custom"] is True
    assert response.json()["is_unilateral"] is True
    assert [
        item["id"] for item in client.get("/fitness/exercises?query=cable").json()
    ] == [exercise_id]
    assert other_client.get("/fitness/exercises?query=cable").json() == []

    updated = client.patch(
        f"/fitness/exercises/{exercise_id}",
        json={
            "name": "My Cable Fly",
            "measurement_schema": "reps_load",
            "equipment": "cable",
            "primary_muscles": ["chest", "shoulders"],
            "is_unilateral": False,
        },
    )
    assert updated.status_code == 200
    assert updated.json()["name"] == "My Cable Fly"
    assert updated.json()["primary_muscles"] == ["chest", "shoulders"]
    assert updated.json()["is_unilateral"] is False
    assert other_client.patch(
        f"/fitness/exercises/{exercise_id}",
        json={"name": "No", "measurement_schema": "reps_load"},
    ).status_code == 404


def test_exercise_options_use_catalog_and_keep_custom_values_private(
    session, item, user, client, make_user
) -> None:
    session.add_all(
        [
            ExerciseCatalogItem(
                user_id=user.id,
                source="custom",
                name="My Cable Kickback",
                equipment="cable",
                primary_muscles=["glutes"],
                measurement_schema="reps_load",
            ),
            ExerciseCatalogItem(
                user_id=make_user().id,
                source="custom",
                name="Private Neck Harness",
                equipment="other",
                primary_muscles=["neck"],
                measurement_schema="reps_load",
            ),
        ]
    )
    session.commit()

    response = client.get("/fitness/exercise-options")

    assert response.status_code == 200
    assert response.json()["equipment"] == ["barbell", "cable"]
    assert response.json()["muscles"] == ["chest", "glutes", "shoulders", "triceps"]


def test_create_workout_is_idempotent_and_returns_exercise_summary(item, client) -> None:
    payload = _workout_payload(item)

    created = client.post("/fitness/workouts", json=payload)
    repeated = client.post("/fitness/workouts", json=payload)

    assert created.status_code == 201
    assert repeated.status_code == 201
    assert repeated.json()["id"] == created.json()["id"]
    assert created.json()["summary"] == {
        "exercise_count": 1,
        "completed_set_count": 1,
        "volume_kg": 480.0,
    }
    assert created.json()["muscles_trained"][0] == {
        "muscle": "chest",
        "set_equivalents": 1.0,
    }
    assert created.json()["exercises"][0]["sets"][1]["status"] == "planned"

    overview = client.get("/fitness/overview")
    assert overview.status_code == 200
    assert overview.json()["recent_workouts"][0]["id"] == created.json()["id"]


def test_workout_revision_rejects_stale_updates(item, client) -> None:
    created = client.post("/fitness/workouts", json=_workout_payload(item)).json()
    update = _workout_payload(item)
    update.pop("client_id")
    update["revision"] = created["revision"]
    update["notes"] = "Updated"

    response = client.put(f"/fitness/workouts/{created['id']}", json=update)
    stale = client.put(f"/fitness/workouts/{created['id']}", json=update)

    assert response.status_code == 200
    assert response.json()["notes"] == "Updated"
    assert response.json()["revision"] == created["revision"] + 1
    assert stale.status_code == 409


def test_saves_whose_replies_were_lost_can_be_sent_again(client, payload) -> None:
    created = client.post("/fitness/workouts", json=payload).json()
    path = f"/fitness/workouts/{created['id']}"
    update = {**payload, "revision": created["revision"]}

    replies = [
        client.put(path, json={**update, "notes": notes})
        for notes in ("First", "Second", "Third")
    ]

    assert [reply.status_code for reply in replies] == [200, 200, 200]
    assert replies[-1].json()["notes"] == "Third"


def test_a_change_from_another_device_is_never_overwritten(client, payload) -> None:
    created = client.post("/fitness/workouts", json=payload).json()
    path = f"/fitness/workouts/{created['id']}"
    update = {**payload, "revision": created["revision"]}

    lost = client.put(path, json=update).json()
    tablet = {
        **update,
        "revision": lost["revision"],
        "editor_id": "tablet-editor",
        "notes": "Tablet",
    }
    other = client.put(path, json=tablet)
    stale = client.put(path, json={**update, "notes": "Phone"})

    assert other.status_code == 200
    assert stale.status_code == 409
    assert client.get(path).json()["notes"] == "Tablet"


def test_combining_workouts_is_not_mistaken_for_a_lost_reply(client, payload) -> None:
    target = client.post("/fitness/workouts", json=payload).json()
    other = client.post(
        "/fitness/workouts",
        json={**payload, "client_id": "client-workout-0002"},
    ).json()
    client.post(f"/fitness/workouts/{target['id']}/merge/{other['id']}")

    stale = client.put(
        f"/fitness/workouts/{target['id']}",
        json={**payload, "revision": target["revision"]},
    )

    assert stale.status_code == 409


def test_a_save_that_waited_for_another_save_is_refused(session, client, payload, monkeypatch) -> None:
    created = client.post("/fitness/workouts", json=payload).json()
    path = f"/fitness/workouts/{created['id']}"
    wait_for_other_saves = fitness_routes._wait_for_other_saves

    def other_save_finishes_first(*args) -> None:
        monkeypatch.setattr(fitness_routes, "_wait_for_other_saves", wait_for_other_saves)
        other = {**payload, "editor_id": "tablet-editor", "notes": "From the tablet"}
        assert client.put(path, json={**other, "revision": created["revision"]}).status_code == 200

    monkeypatch.setattr(fitness_routes, "_wait_for_other_saves", other_save_finishes_first)
    late = client.put(path, json={**payload, "revision": created["revision"], "notes": "From the phone"})

    assert late.status_code == 409
    assert client.get(path).json()["notes"] == "From the tablet"


@pytest.mark.parametrize(("second_id", "expected"), [("start-0001", 201), ("start-0002", 409)])
def test_a_routine_start_that_waited_for_another_adds_no_second_workout(
    client, monkeypatch, second_id, expected
) -> None:
    routine = client.post("/fitness/routines", json={"name": "Push", "exercises": []}).json()
    path = f"/fitness/routines/{routine['id']}/start?client_id="
    wait_for_other_saves = fitness_routes._wait_for_other_saves
    first = {}

    def other_start_finishes_first(*args) -> None:
        monkeypatch.setattr(fitness_routes, "_wait_for_other_saves", wait_for_other_saves)
        first.update(client.post(path + "start-0001").json())

    monkeypatch.setattr(fitness_routes, "_wait_for_other_saves", other_start_finishes_first)
    late = client.post(path + second_id)

    assert late.status_code == expected
    assert client.get("/fitness/overview").json()["active_workout"]["id"] == first["id"]
    if expected == 201:
        assert late.json()["id"] == first["id"]


def test_merging_a_watch_workout_into_a_logged_one_keeps_its_source_record(
    session, user, client, payload
) -> None:
    connection = HealthConnection(user_id=user.id, provider="google_health")
    session.add(connection)
    session.flush()
    record = RawHealthRecord(
        user_id=user.id,
        connection_id=connection.id,
        data_type="exercise",
        source_record_id="watch-workout",
        raw_json={},
        content_hash="watch-workout",
    )
    session.add(record)
    session.flush()
    watch = _provider_workout(session, user, "watch-workout", workout_type="running", minutes=60)
    watch.raw_record_id = record.id
    session.scalar(select(WorkoutSource)).raw_record_id = record.id
    session.commit()
    later = {"start_time": START + timedelta(hours=5), "end_time": START + timedelta(hours=6)}
    logged = client.post(
        "/fitness/workouts", json=payload | {key: value.isoformat() for key, value in later.items()}
    ).json()

    merged = client.post(f"/fitness/workouts/{logged['id']}/merge/{watch.id}")

    assert merged.status_code == 200
    session.expire_all()
    assert session.get(Workout, logged["id"]).raw_record_id == record.id
    assert session.get(Workout, watch.id).raw_record_id is None
    assert session.scalar(select(WorkoutSource)).workout_id == logged["id"]
    normalize_provider_workout(
        session,
        account=connection,
        raw_record=record,
        payload={"exerciseType": "running"},
        start_time=START,
        end_time=START + timedelta(hours=1),
    )
    session.commit()
    active = session.scalars(select(Workout.id).where(Workout.deleted_at.is_(None))).all()
    assert active == [logged["id"]]


def test_creating_again_after_a_lost_reply_keeps_the_latest_sets(client, payload) -> None:
    created = client.post("/fitness/workouts", json={**payload, "exercises": []}).json()

    retried = client.post("/fitness/workouts", json=payload)
    retried_again = client.post("/fitness/workouts", json={**payload, "notes": "Latest"})

    assert retried.json()["id"] == created["id"]
    assert len(retried.json()["exercises"]) == len(payload["exercises"])
    assert retried_again.json()["notes"] == "Latest"


def test_unilateral_workout_volume_counts_both_sides(item, client) -> None:
    payload = _workout_payload(item, client_id="unilateral-workout-0001")
    payload["exercises"][0]["sets"] = [
        {
            "status": "completed",
            "reps": 10,
            "load_value": 20,
            "load_unit": "kg",
            "side_count": 2,
        }
    ]

    created = client.post("/fitness/workouts", json=payload)

    assert created.status_code == 201
    assert created.json()["summary"]["volume_kg"] == 400.0


def test_exercise_favorite_history_and_save_as_routine(item, client) -> None:
    workout = client.post("/fitness/workouts", json=_workout_payload(item)).json()

    assert client.post(f"/fitness/exercises/{item.id}/favorite").status_code == 204
    search = client.get("/fitness/exercises?query=bench").json()
    assert search[0]["id"] == item.id
    assert search[0]["is_favorite"] is True
    assert search[0]["use_count"] == 1
    assert client.get("/fitness/exercises?query=barbell").json()[0]["id"] == item.id
    assert client.get("/fitness/exercises?query=chest").json()[0]["id"] == item.id

    history = client.get(f"/fitness/exercises/{item.id}/history")
    assert history.status_code == 200
    assert history.json()["records"]["estimated_one_rep_max_kg"] == 80.0
    assert history.json()["records"]["total_volume_kg"] == 480.0

    routine = client.post(
        f"/fitness/workouts/{workout['id']}/save-as-routine",
        json={"name": "Saved Push", "scheduled_weekdays": [1, 4]},
    )
    assert routine.status_code == 201
    assert routine.json()["name"] == "Saved Push"
    assert routine.json()["exercises"][0]["target_sets"] == 1
    assert routine.json()["exercises"][0]["target_reps_min"] == 8


def test_routine_start_snapshots_planned_sets_and_marks_due(item, client) -> None:
    weekday = datetime.now(UTC).astimezone().isoweekday()
    routine_response = client.post(
        "/fitness/routines",
        json={
            "name": "Push Day",
            "scheduled_weekdays": [weekday],
            "is_favorite": True,
            "exercises": [
                {
                    "exercise_id": item.id,
                    "name": item.name,
                    "measurement_schema": "reps_load",
                    "target_sets": 3,
                    "target_reps_min": 8,
                    "target_reps_max": 10,
                    "target_load_value": 60,
                    "target_load_unit": "kg",
                    "rest_seconds": 150,
                }
            ],
        },
    )

    assert routine_response.status_code == 201
    routine = routine_response.json()
    overview = client.get("/fitness/overview").json()
    assert overview["due_routines"][0]["id"] == routine["id"]

    started = client.post(f"/fitness/routines/{routine['id']}/start?client_id=routine-start-0001")
    assert started.status_code == 201
    assert started.json()["status"] == "active"
    assert len(started.json()["exercises"][0]["sets"]) == 3
    assert all(item["status"] == "planned" for item in started.json()["exercises"][0]["sets"])


def test_exercises_say_what_equipment_they_use(session, item, client) -> None:
    item.equipment = "dumbbell"
    session.commit()
    exercise = {"exercise_id": item.id, "name": item.name, "measurement_schema": "reps_load"}
    routine = client.post("/fitness/routines", json={"name": "Press", "exercises": [exercise]}).json()
    started = client.post(f"/fitness/routines/{routine['id']}/start?client_id=equipment-0001").json()
    without_catalogue = client.post(
        "/fitness/routines", json={"name": "Own", "exercises": [exercise | {"exercise_id": None}]}
    ).json()

    assert routine["exercises"][0]["equipment"] == "dumbbell"
    assert started["exercises"][0]["equipment"] == "dumbbell"
    saved = client.get(f"/fitness/workouts/{started['id']}").json()
    assert saved["exercises"] == started["exercises"]
    overview = client.get("/fitness/overview").json()
    assert overview["active_workout"]["exercises"][0]["equipment"] == "dumbbell"
    assert without_catalogue["exercises"][0]["equipment"] is None
    assert without_catalogue["exercises"][0]["is_unilateral"] is False


def test_manual_workout_enriches_high_confidence_wearable_match(
    session, user, item, client
) -> None:
    provider = _provider_workout(
        session, user, "provider-workout-1", workout_type="strength", minutes=60
    )

    response = client.post("/fitness/workouts", json=_workout_payload(item))

    assert response.status_code == 201
    assert response.json()["id"] == provider.id
    assert response.json()["origin"] == "mixed"
    assert response.json()["sources"][0]["source_record_id"] == "provider-workout-1"
    assert response.json()["summary"]["completed_set_count"] == 1

    session.expire_all()
    source = session.scalar(select(WorkoutSource).where(WorkoutSource.workout_id == provider.id))
    original_source_times = (source.start_time, source.end_time)
    before_muscular_load = _strain_score(session, user).components["muscular_load"]["load_points"]

    update = _workout_payload(item)
    update.pop("client_id")
    update["revision"] = response.json()["revision"]
    update["start_time"] = (START + timedelta(minutes=5)).isoformat()
    update["end_time"] = (START + timedelta(hours=1, minutes=5)).isoformat()
    update["notes"] = "Corrected session"
    update["exercises"][0]["notes"] = "Corrected exercise"
    update["exercises"][0]["sets"][1]["status"] = "completed"
    update["exercises"][0]["sets"][1]["notes"] = "Corrected set"

    updated = client.put(f"/fitness/workouts/{provider.id}", json=update)

    assert updated.status_code == 200
    assert updated.json()["summary"] == {
        "exercise_count": 1,
        "completed_set_count": 2,
        "volume_kg": 960.0,
    }
    assert updated.json()["exercises"][0]["notes"] == "Corrected exercise"
    assert updated.json()["exercises"][0]["sets"][1]["notes"] == "Corrected set"
    session.expire_all()
    muscular_load = _strain_score(session, user).components["muscular_load"]["load_points"]
    assert muscular_load > before_muscular_load
    assert session.scalar(select(DailySummary).where(
        DailySummary.user_id == user.id,
        DailySummary.summary_date == START.date(),
    )).workout_count == 1
    source = session.scalar(select(WorkoutSource).where(WorkoutSource.workout_id == provider.id))
    assert (source.start_time, source.end_time) == original_source_times

    detail = client.get(f"/workouts/{provider.id}").json()
    assert detail["strength_session"]["summary"]["completed_set_count"] == 2
    assert detail["provenance"]["original_source"] == "google_health"
    assert detail["provenance"]["current_origin"] == "mixed"
    assert detail["provenance"]["last_edited_at"] is not None


def test_deleted_workout_is_hidden_but_retains_source_tombstone(session, user, client) -> None:
    workout = _provider_workout(session, user, "delete-source-1", workout_type="run", minutes=30)

    response = client.delete(f"/fitness/workouts/{workout.id}")

    assert response.status_code == 204
    assert client.get("/fitness/overview").json()["recent_workouts"] == []
    session.expire_all()
    retained = session.get(Workout, workout.id)
    assert retained is not None
    assert retained.deleted_at is not None
    assert session.query(WorkoutSource).filter_by(workout_id=workout.id).count() == 1


def test_match_suggestions_agree_with_each_workouts_matches(item, client, other_client) -> None:
    sets = [{"status": "completed", "reps": 8}]
    first = _logged_workout(client, item, "overlap-0001", start=START, sets=sets)
    second = _logged_workout(
        client,
        item,
        "overlap-0002",
        start=START + timedelta(minutes=12),
        sets=sets,
        workout_type="run",
    )
    _logged_workout(client, item, "separate-0001", start=START - timedelta(days=1), sets=sets)
    _logged_workout(other_client, item, "overlap-0003", start=START, sets=sets)

    expected = [
        {
            "workout_id": workout["id"],
            "matches": client.get(f"/fitness/workouts/{workout['id']}/matches").json(),
        }
        for workout in (second, first)
    ]
    suggestions = client.get("/fitness/match-suggestions")

    assert suggestions.status_code == 200
    assert suggestions.json() == expected
    assert [match["workout"]["id"] for match in expected[0]["matches"]] == [first["id"]]
    assert expected[0]["matches"][0]["confidence"] == "medium"
    assert other_client.get("/fitness/match-suggestions").json() == []

    assert client.post(
        f"/fitness/workouts/{first['id']}/reject-match/{second['id']}"
    ).status_code == 204
    assert client.get("/fitness/match-suggestions").json() == []


def test_previous_sets_come_from_the_latest_workout_with_each_exercise(
    item, client, other_client
) -> None:
    def logged(client_id, days_ago, reps, status="completed"):
        return _logged_workout(
            client,
            item,
            client_id,
            start=START - timedelta(days=days_ago),
            sets=[{"status": status, "reps": reps}, {"status": "planned", "reps": 99}],
        )

    logged("previous-0001", 3, 5)
    latest = logged("previous-0002", 1, 7)
    logged("previous-0003", 0, 9, status="planned")
    path = f"/fitness/previous-sets?exercise_id={item.id}&exercise_id=missing"

    newest = client.get(path)
    assert newest.status_code == 200
    assert list(newest.json()) == [item.id]
    assert [row["reps"] for row in newest.json()[item.id]] == [7]
    assert newest.json()[item.id][0] == latest["exercises"][0]["sets"][0]
    older = client.get(f"{path}&exclude_workout_id={latest['id']}").json()
    assert [row["reps"] for row in older[item.id]] == [5]
    assert other_client.get(path).json() == {}


def test_fitness_reads_use_a_fixed_number_of_queries(item, client) -> None:
    sets = [{"status": "completed", "reps": 8}] * 3
    for index in range(6):
        _logged_workout(
            client,
            item,
            f"query-cap-{index:04d}",
            start=START + timedelta(days=index // 2, minutes=index % 2 * 12),
            sets=sets,
            workout_type="run" if index % 2 else "strength",
        )
        routine = client.post(
            "/fitness/routines",
            json={
                "name": f"Routine {index}",
                "exercises": [
                    {"exercise_id": item.id, "name": item.name, "measurement_schema": "reps_load"}
                ]
                * 3,
            },
        )
        assert routine.status_code == 201
    active = client.post(
        f"/fitness/routines/{routine.json()['id']}/start?client_id=query-cap-active"
    )
    assert active.status_code == 201

    for path in (
        "/fitness/overview",
        "/fitness/match-suggestions",
        f"/fitness/previous-sets?exercise_id={item.id}",
        "/fitness/routines",
    ):
        with _counted_queries() as statements:
            response = client.get(path)
        assert response.status_code == 200
        assert response.json()
        assert len(statements) < 10, path
