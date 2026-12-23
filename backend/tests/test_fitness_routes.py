from __future__ import annotations

from contextlib import contextmanager
from datetime import UTC, datetime, timedelta

from fastapi.testclient import TestClient
from sqlalchemy import event, select

from app.db.session import engine
from app.main import app
from app.models import (
    DailyScore,
    DailySummary,
    ExerciseCatalogItem,
    User,
    UserProfile,
    Workout,
    WorkoutSource,
)


def _user(session) -> User:
    user = User()
    session.add(user)
    session.flush()
    session.add(UserProfile(user_id=user.id, timezone="Europe/London"))
    session.flush()
    return user


def _catalog_item(session) -> ExerciseCatalogItem:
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
    session.flush()
    return item


def _workout_payload(item: ExerciseCatalogItem, *, client_id: str = "client-workout-0001") -> dict:
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)
    return {
        "client_id": client_id,
        "workout_type": "strength",
        "start_time": start.isoformat(),
        "end_time": (start + timedelta(hours=1)).isoformat(),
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


def _logged_workout(client, headers, item, client_id, *, start, sets, minutes=60, workout_type="strength"):
    payload = _workout_payload(item, client_id=client_id)
    payload["workout_type"] = workout_type
    payload["start_time"] = start.isoformat()
    payload["end_time"] = (start + timedelta(minutes=minutes)).isoformat()
    payload["exercises"][0]["sets"] = sets
    response = client.post("/fitness/workouts", headers=headers, json=payload)
    assert response.status_code == 201
    return response.json()


def test_custom_exercise_is_private_and_searchable(session, auth_headers) -> None:
    owner = _user(session)
    other = _user(session)
    session.commit()
    client = TestClient(app)

    response = client.post(
        "/fitness/exercises",
        headers=auth_headers(owner),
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
        item["id"]
        for item in client.get(
            "/fitness/exercises?query=cable",
            headers=auth_headers(owner),
        ).json()
    ] == [exercise_id]
    assert client.get(
        "/fitness/exercises?query=cable",
        headers=auth_headers(other),
    ).json() == []

    updated = client.patch(
        f"/fitness/exercises/{exercise_id}",
        headers=auth_headers(owner),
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
    assert client.patch(
        f"/fitness/exercises/{exercise_id}",
        headers=auth_headers(other),
        json={"name": "No", "measurement_schema": "reps_load"},
    ).status_code == 404


def test_exercise_options_use_catalog_and_keep_custom_values_private(session, auth_headers) -> None:
    owner = _user(session)
    other = _user(session)
    _catalog_item(session)
    session.add_all(
        [
            ExerciseCatalogItem(
                user_id=owner.id,
                source="custom",
                name="My Cable Kickback",
                equipment="cable",
                primary_muscles=["glutes"],
                measurement_schema="reps_load",
            ),
            ExerciseCatalogItem(
                user_id=other.id,
                source="custom",
                name="Private Neck Harness",
                equipment="other",
                primary_muscles=["neck"],
                measurement_schema="reps_load",
            ),
        ]
    )
    session.commit()
    client = TestClient(app)

    response = client.get("/fitness/exercise-options", headers=auth_headers(owner))

    assert response.status_code == 200
    assert response.json()["equipment"] == ["barbell", "cable"]
    assert response.json()["muscles"] == ["chest", "glutes", "shoulders", "triceps"]


def test_create_workout_is_idempotent_and_returns_exercise_summary(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    payload = _workout_payload(item)

    created = client.post("/fitness/workouts", headers=headers, json=payload)
    repeated = client.post("/fitness/workouts", headers=headers, json=payload)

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

    overview = client.get("/fitness/overview", headers=headers)
    assert overview.status_code == 200
    assert overview.json()["recent_workouts"][0]["id"] == created.json()["id"]


def test_workout_revision_rejects_stale_updates(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    created = client.post(
        "/fitness/workouts",
        headers=headers,
        json=_workout_payload(item),
    ).json()
    update = _workout_payload(item)
    update.pop("client_id")
    update["revision"] = created["revision"]
    update["notes"] = "Updated"

    response = client.put(f"/fitness/workouts/{created['id']}", headers=headers, json=update)
    stale = client.put(f"/fitness/workouts/{created['id']}", headers=headers, json=update)

    assert response.status_code == 200
    assert response.json()["notes"] == "Updated"
    assert response.json()["revision"] == created["revision"] + 1
    assert stale.status_code == 409


def _editor_client(session, auth_headers):
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    return TestClient(app), auth_headers(user), {**_workout_payload(item), "editor_id": "phone-editor"}


def test_saves_whose_replies_were_lost_can_be_sent_again(session, auth_headers) -> None:
    client, headers, payload = _editor_client(session, auth_headers)
    created = client.post("/fitness/workouts", headers=headers, json=payload).json()
    path = f"/fitness/workouts/{created['id']}"
    update = {**payload, "revision": created["revision"]}

    replies = [
        client.put(path, headers=headers, json={**update, "notes": notes})
        for notes in ("First", "Second", "Third")
    ]

    assert [reply.status_code for reply in replies] == [200, 200, 200]
    assert replies[-1].json()["notes"] == "Third"


def test_a_change_from_another_device_is_never_overwritten(session, auth_headers) -> None:
    client, headers, payload = _editor_client(session, auth_headers)
    created = client.post("/fitness/workouts", headers=headers, json=payload).json()
    path = f"/fitness/workouts/{created['id']}"
    update = {**payload, "revision": created["revision"]}

    lost = client.put(path, headers=headers, json=update).json()
    tablet = {**update, "revision": lost["revision"], "editor_id": "tablet-editor", "notes": "Tablet"}
    other = client.put(path, headers=headers, json=tablet)
    stale = client.put(path, headers=headers, json={**update, "notes": "Phone"})

    assert other.status_code == 200
    assert stale.status_code == 409
    assert client.get(path, headers=headers).json()["notes"] == "Tablet"


def test_combining_workouts_is_not_mistaken_for_a_lost_reply(session, auth_headers) -> None:
    client, headers, payload = _editor_client(session, auth_headers)
    target = client.post("/fitness/workouts", headers=headers, json=payload).json()
    other = client.post(
        "/fitness/workouts",
        headers=headers,
        json={**payload, "client_id": "client-workout-0002"},
    ).json()
    client.post(f"/fitness/workouts/{target['id']}/merge/{other['id']}", headers=headers)

    stale = client.put(
        f"/fitness/workouts/{target['id']}",
        headers=headers,
        json={**payload, "revision": target["revision"]},
    )

    assert stale.status_code == 409


def test_creating_again_after_a_lost_reply_keeps_the_latest_sets(session, auth_headers) -> None:
    client, headers, payload = _editor_client(session, auth_headers)
    created = client.post("/fitness/workouts", headers=headers, json={**payload, "exercises": []}).json()

    retried = client.post("/fitness/workouts", headers=headers, json=payload)
    retried_again = client.post("/fitness/workouts", headers=headers, json={**payload, "notes": "Latest"})

    assert retried.json()["id"] == created["id"]
    assert len(retried.json()["exercises"]) == len(payload["exercises"])
    assert retried_again.json()["notes"] == "Latest"


def test_unilateral_workout_volume_counts_both_sides(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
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

    created = TestClient(app).post(
        "/fitness/workouts",
        headers=auth_headers(user),
        json=payload,
    )

    assert created.status_code == 201
    assert created.json()["summary"]["volume_kg"] == 400.0


def test_exercise_favorite_history_and_save_as_routine(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    workout = client.post(
        "/fitness/workouts",
        headers=headers,
        json=_workout_payload(item),
    ).json()

    assert client.post(
        f"/fitness/exercises/{item.id}/favorite",
        headers=headers,
    ).status_code == 204
    search = client.get("/fitness/exercises?query=bench", headers=headers).json()
    assert search[0]["id"] == item.id
    assert search[0]["is_favorite"] is True
    assert search[0]["use_count"] == 1
    assert client.get("/fitness/exercises?query=barbell", headers=headers).json()[0]["id"] == item.id
    assert client.get("/fitness/exercises?query=chest", headers=headers).json()[0]["id"] == item.id

    history = client.get(
        f"/fitness/exercises/{item.id}/history",
        headers=headers,
    )
    assert history.status_code == 200
    assert history.json()["records"]["estimated_one_rep_max_kg"] == 80.0
    assert history.json()["records"]["total_volume_kg"] == 480.0

    routine = client.post(
        f"/fitness/workouts/{workout['id']}/save-as-routine",
        headers=headers,
        json={"name": "Saved Push", "scheduled_weekdays": [1, 4]},
    )
    assert routine.status_code == 201
    assert routine.json()["name"] == "Saved Push"
    assert routine.json()["exercises"][0]["target_sets"] == 1
    assert routine.json()["exercises"][0]["target_reps_min"] == 8


def test_routine_start_snapshots_planned_sets_and_marks_due(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    weekday = datetime.now(UTC).astimezone().isoweekday()
    routine_response = client.post(
        "/fitness/routines",
        headers=headers,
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
    overview = client.get("/fitness/overview", headers=headers).json()
    assert overview["due_routines"][0]["id"] == routine["id"]

    started = client.post(
        f"/fitness/routines/{routine['id']}/start?client_id=routine-start-0001",
        headers=headers,
    )
    assert started.status_code == 201
    assert started.json()["status"] == "active"
    assert len(started.json()["exercises"][0]["sets"]) == 3
    assert all(item["status"] == "planned" for item in started.json()["exercises"][0]["sets"])


def test_manual_workout_enriches_high_confidence_wearable_match(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)
    provider = Workout(
        user_id=user.id,
        workout_type="strength",
        start_time=start,
        end_time=start + timedelta(hours=1),
        civil_date=start.date(),
        duration_seconds=3600,
        origin="wearable",
        status="completed",
        raw_summary={},
    )
    session.add(provider)
    session.flush()
    session.add(
        WorkoutSource(
            user_id=user.id,
            workout_id=provider.id,
            provider="google_health",
            source_record_id="provider-workout-1",
            start_time=provider.start_time,
            end_time=provider.end_time,
            payload={},
        )
    )
    session.commit()

    response = TestClient(app).post(
        "/fitness/workouts",
        headers=auth_headers(user),
        json=_workout_payload(item),
    )

    assert response.status_code == 201
    assert response.json()["id"] == provider.id
    assert response.json()["origin"] == "mixed"
    assert response.json()["sources"][0]["source_record_id"] == "provider-workout-1"
    assert response.json()["summary"]["completed_set_count"] == 1

    session.expire_all()
    source = session.scalar(select(WorkoutSource).where(WorkoutSource.workout_id == provider.id))
    original_source_times = (source.start_time, source.end_time)
    before = session.scalar(select(DailyScore).where(
        DailyScore.user_id == user.id,
        DailyScore.score_date == start.date(),
        DailyScore.score_type == "strain",
    ))
    before_muscular_load = before.components["muscular_load"]["load_points"]

    update = _workout_payload(item)
    update.pop("client_id")
    update["revision"] = response.json()["revision"]
    update["start_time"] = (start + timedelta(minutes=5)).isoformat()
    update["end_time"] = (start + timedelta(hours=1, minutes=5)).isoformat()
    update["notes"] = "Corrected session"
    update["exercises"][0]["notes"] = "Corrected exercise"
    update["exercises"][0]["sets"][1]["status"] = "completed"
    update["exercises"][0]["sets"][1]["notes"] = "Corrected set"

    updated = TestClient(app).put(
        f"/fitness/workouts/{provider.id}",
        headers=auth_headers(user),
        json=update,
    )

    assert updated.status_code == 200
    assert updated.json()["summary"] == {
        "exercise_count": 1,
        "completed_set_count": 2,
        "volume_kg": 960.0,
    }
    assert updated.json()["exercises"][0]["notes"] == "Corrected exercise"
    assert updated.json()["exercises"][0]["sets"][1]["notes"] == "Corrected set"
    session.expire_all()
    after = session.scalar(select(DailyScore).where(
        DailyScore.user_id == user.id,
        DailyScore.score_date == start.date(),
        DailyScore.score_type == "strain",
    ))
    assert after.components["muscular_load"]["load_points"] > before_muscular_load
    assert session.scalar(select(DailySummary).where(
        DailySummary.user_id == user.id,
        DailySummary.summary_date == start.date(),
    )).workout_count == 1
    source = session.scalar(select(WorkoutSource).where(WorkoutSource.workout_id == provider.id))
    assert (source.start_time, source.end_time) == original_source_times

    detail = TestClient(app).get(
        f"/workouts/{provider.id}",
        headers=auth_headers(user),
    ).json()
    assert detail["strength_session"]["summary"]["completed_set_count"] == 2
    assert detail["provenance"]["original_source"] == "google_health"
    assert detail["provenance"]["current_origin"] == "mixed"
    assert detail["provenance"]["last_edited_at"] is not None


def test_deleted_workout_is_hidden_but_retains_source_tombstone(session, auth_headers) -> None:
    user = _user(session)
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)
    workout = Workout(
        user_id=user.id,
        workout_type="run",
        start_time=start,
        end_time=start + timedelta(minutes=30),
        civil_date=start.date(),
        duration_seconds=1800,
        origin="wearable",
        status="completed",
        raw_summary={},
    )
    session.add(workout)
    session.flush()
    session.add(
        WorkoutSource(
            user_id=user.id,
            workout_id=workout.id,
            provider="google_health",
            source_record_id="delete-source-1",
            payload={},
        )
    )
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)

    response = client.delete(f"/fitness/workouts/{workout.id}", headers=headers)

    assert response.status_code == 204
    assert client.get("/fitness/overview", headers=headers).json()["recent_workouts"] == []
    session.expire_all()
    retained = session.get(Workout, workout.id)
    assert retained is not None
    assert retained.deleted_at is not None
    assert session.query(WorkoutSource).filter_by(workout_id=workout.id).count() == 1


def test_match_suggestions_agree_with_each_workouts_matches(session, auth_headers) -> None:
    user = _user(session)
    other = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)
    sets = [{"status": "completed", "reps": 8}]
    first = _logged_workout(client, headers, item, "overlap-0001", start=start, sets=sets)
    second = _logged_workout(
        client,
        headers,
        item,
        "overlap-0002",
        start=start + timedelta(minutes=12),
        sets=sets,
        workout_type="run",
    )
    _logged_workout(client, headers, item, "separate-0001", start=start - timedelta(days=1), sets=sets)
    _logged_workout(client, auth_headers(other), item, "overlap-0003", start=start, sets=sets)

    expected = [
        {
            "workout_id": workout["id"],
            "matches": client.get(f"/fitness/workouts/{workout['id']}/matches", headers=headers).json(),
        }
        for workout in (second, first)
    ]
    suggestions = client.get("/fitness/match-suggestions", headers=headers)

    assert suggestions.status_code == 200
    assert suggestions.json() == expected
    assert [match["workout"]["id"] for match in expected[0]["matches"]] == [first["id"]]
    assert expected[0]["matches"][0]["confidence"] == "medium"
    assert client.get("/fitness/match-suggestions", headers=auth_headers(other)).json() == []

    assert client.post(
        f"/fitness/workouts/{first['id']}/reject-match/{second['id']}", headers=headers
    ).status_code == 204
    assert client.get("/fitness/match-suggestions", headers=headers).json() == []


def test_previous_sets_come_from_the_latest_workout_with_each_exercise(session, auth_headers) -> None:
    user = _user(session)
    other = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)

    def logged(client_id, days_ago, reps, status="completed"):
        return _logged_workout(
            client,
            headers,
            item,
            client_id,
            start=start - timedelta(days=days_ago),
            sets=[{"status": status, "reps": reps}, {"status": "planned", "reps": 99}],
        )

    logged("previous-0001", 3, 5)
    latest = logged("previous-0002", 1, 7)
    logged("previous-0003", 0, 9, status="planned")
    path = f"/fitness/previous-sets?exercise_id={item.id}&exercise_id=missing"

    newest = client.get(path, headers=headers)
    assert newest.status_code == 200
    assert list(newest.json()) == [item.id]
    assert [row["reps"] for row in newest.json()[item.id]] == [7]
    assert newest.json()[item.id][0] == latest["exercises"][0]["sets"][0]
    older = client.get(f"{path}&exclude_workout_id={latest['id']}", headers=headers).json()
    assert [row["reps"] for row in older[item.id]] == [5]
    assert client.get(path, headers=auth_headers(other)).json() == {}


def test_fitness_reads_use_a_fixed_number_of_queries(session, auth_headers) -> None:
    user = _user(session)
    item = _catalog_item(session)
    session.commit()
    client = TestClient(app)
    headers = auth_headers(user)
    start = datetime(2026, 7, 22, 17, 0, tzinfo=UTC)
    sets = [{"status": "completed", "reps": 8}] * 3
    for index in range(6):
        _logged_workout(
            client,
            headers,
            item,
            f"query-cap-{index:04d}",
            start=start + timedelta(days=index // 2, minutes=index % 2 * 12),
            sets=sets,
            workout_type="run" if index % 2 else "strength",
        )
        routine = client.post(
            "/fitness/routines",
            headers=headers,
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
        f"/fitness/routines/{routine.json()['id']}/start?client_id=query-cap-active", headers=headers
    )
    assert active.status_code == 201

    for path in (
        "/fitness/overview",
        "/fitness/match-suggestions",
        f"/fitness/previous-sets?exercise_id={item.id}",
        "/fitness/routines",
    ):
        with _counted_queries() as statements:
            response = client.get(path, headers=headers)
        assert response.status_code == 200
        assert response.json()
        assert len(statements) < 10, path
