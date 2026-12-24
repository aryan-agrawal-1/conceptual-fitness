from __future__ import annotations

from datetime import date, datetime, UTC

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.main import app
from app.models import DailyContext, MetricSample, User, UserProfile


EMAIL = "profile@example.com"


@pytest.fixture
def user(make_user) -> User:
    return make_user(EMAIL)


@pytest.fixture
def client(user, signed_in) -> TestClient:
    return signed_in(user)


def _sample(user, metric: str, day: date, value: float, unit: str, source: str) -> MetricSample:
    return MetricSample(
        user_id=user.id,
        metric=metric,
        observed_at=datetime(day.year, day.month, day.day, 9, tzinfo=UTC),
        civil_date=day,
        value=value,
        unit=unit,
        source_platform=source,
    )


def test_profile_get_creates_default_profile(session, user, client) -> None:
    response = client.get("/profile")

    assert response.status_code == 200
    payload = response.json()
    assert payload["user_id"] == user.id
    assert payload["timezone"] == "UTC"
    assert payload["sleep_target_minutes"] == 480
    assert payload["fitness_goal"] is None
    assert payload["primary_goal"] is None
    assert payload["secondary_goals"] == []
    assert payload["constraints"] == {
        "schedule": [],
        "equipment": [],
        "injuries": [],
        "dietary_preferences": [],
        "sleep_schedule": None,
    }
    assert payload["unit_system"] == "metric"
    assert payload["height_provenance"] == {
        "preference": "device",
        "active_source": None,
        "updated_at": None,
    }
    assert payload["weather_enabled"] is False
    assert payload["height_source_preference"] == "device"
    assert payload["weight_source_preference"] == "device"
    assert payload["onboarding_completed_at"] is None
    assert session.scalar(select(UserProfile).where(UserProfile.user_id == user.id)) is not None


def test_profile_patch_updates_supported_fields(client) -> None:
    response = client.patch(
        "/profile",
        json={
            "timezone": "Europe/London",
            "birth_year": 1994,
            "sex": "male",
            "height_cm": 181.5,
            "weight_kg": 78.2,
            "weather_enabled": True,
            "location_permission_status": "authorized",
            "height_source_preference": "manual",
            "weight_source_preference": "manual",
            "fitness_goal": "improve_cardio",
            "secondary_goals": ["build strength", "improve mobility"],
            "constraints": {
                "schedule": ["Weekdays after 18:00"],
                "equipment": ["Dumbbells"],
                "injuries": ["Previous left ankle sprain"],
                "dietary_preferences": ["Vegetarian"],
                "sleep_schedule": "23:00-07:00",
            },
            "unit_system": "imperial",
            "sleep_target_minutes": 510,
            "onboarding_completed": True,
        },
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["timezone"] == "Europe/London"
    assert payload["birth_year"] == 1994
    assert payload["height_cm"] == 181.5
    assert payload["weight_kg"] == 78.2
    assert payload["weather_enabled"] is True
    assert payload["location_permission_status"] == "authorized"
    assert payload["height_source_preference"] == "manual"
    assert payload["weight_source_preference"] == "manual"
    assert payload["fitness_goal"] == "improve_cardio"
    assert payload["primary_goal"] == "improve_cardio"
    assert payload["secondary_goals"] == ["build strength", "improve mobility"]
    assert payload["constraints"]["equipment"] == ["Dumbbells"]
    assert payload["constraints"]["sleep_schedule"] == "23:00-07:00"
    assert payload["unit_system"] == "imperial"
    assert payload["sleep_target_minutes"] == 510
    assert payload["onboarding_completed_at"] is not None


def test_profile_primary_goal_alias_partial_constraints_and_explicit_clears(client) -> None:
    first = client.patch(
        "/profile",
        json={
            "primary_goal": "  Run a marathon  ",
            "secondary_goals": ["  Sleep better  ", "Sleep better"],
            "constraints": {"equipment": ["  Treadmill  "]},
        },
    )
    retry = client.patch(
        "/profile",
        json={
            "fitness_goal": " Run a marathon ",
            "primary_goal": "Run a marathon",
            "secondary_goals": ["Sleep better"],
            "constraints": {"equipment": ["Treadmill"]},
        },
    )

    assert first.status_code == retry.status_code == 200
    assert retry.json()["fitness_goal"] == "Run a marathon"
    assert retry.json()["secondary_goals"] == ["Sleep better"]
    assert retry.json()["constraints"]["equipment"] == ["Treadmill"]

    cleared = client.patch(
        "/profile",
        json={"primary_goal": None, "secondary_goals": [], "constraints": None},
    )

    assert cleared.status_code == 200
    assert cleared.json()["fitness_goal"] is None
    assert cleared.json()["secondary_goals"] == []
    assert cleared.json()["constraints"]["equipment"] == []


@pytest.mark.parametrize(
    "update",
    [
        {"fitness_goal": "strength", "primary_goal": "endurance"},
        {"constraints": {"unsupported": ["value"]}},
        {"weight_source_preference": None},
        {"timezone": "Not/AZone"},
        {"sex": "other"},
    ],
)
def test_profile_rejects_invalid_updates(client, update) -> None:
    assert client.patch("/profile", json=update).status_code == 422


def test_profile_reports_preferred_body_metric_provenance(session, user, client) -> None:
    session.add_all(
        [
            _sample(user, "weight", date(2026, 6, 20), 80, "kg", "FITBIT"),
            _sample(user, "weight", date(2026, 6, 21), 79, "kg", "manual"),
        ]
    )
    session.commit()
    provider = client.get("/profile")
    manual = client.patch("/profile", json={"weight_source_preference": "manual"})

    assert provider.status_code == manual.status_code == 200
    assert provider.json()["weight_kg"] == 80
    assert provider.json()["weight_provenance"] == {
        "preference": "device",
        "active_source": "FITBIT",
        "updated_at": "2026-06-20T09:00:00",
    }
    assert manual.json()["weight_provenance"] == {
        "preference": "manual",
        "active_source": "manual",
        "updated_at": "2026-06-21T09:00:00",
    }
    assert manual.json()["weight_kg"] == 79


def test_manual_body_metrics_preference_blocks_synced_profile_overwrite(
    session, user, client
) -> None:
    profile = UserProfile(
        user_id=user.id,
        timezone="UTC",
        height_cm=181,
        weight_kg=78,
        height_source_preference="manual",
        weight_source_preference="manual",
        sleep_target_minutes=480,
    )
    session.add_all(
        [
            profile,
            _sample(user, "height", date(2026, 6, 22), 1.9, "meters", "FITBIT"),
            _sample(user, "weight", date(2026, 6, 22), 86, "kg", "FITBIT"),
        ]
    )
    session.commit()
    response = client.get("/body-metrics")

    assert response.status_code == 200
    payload = response.json()
    assert payload["height_cm"] == 181
    assert payload["weight_kg"] == 78


def test_tags_crud_is_scoped_to_current_user(session, client, make_user, signed_in) -> None:
    create_response = client.post(
        "/tags",
        json={
            "date": "2026-06-19",
            "type": "caffeine",
            "severity": "moderate",
            "value": {"amount_mg": 160, "time": "15:30"},
        },
    )
    assert create_response.status_code == 201
    tag = create_response.json()
    assert tag["type"] == "caffeine"
    assert tag["source"] == "manual"

    list_response = client.get("/tags", params={"start": "2026-06-18", "end": "2026-06-20"})
    assert list_response.status_code == 200
    assert [item["id"] for item in list_response.json()] == [tag["id"]]

    blocked_response = signed_in(make_user()).patch(
        f"/tags/{tag['id']}",
        json={"severity": "high"},
    )
    assert blocked_response.status_code == 404

    update_response = client.patch(
        f"/tags/{tag['id']}",
        json={"severity": "high", "value": {"amount_mg": 200}},
    )
    assert update_response.status_code == 200
    assert update_response.json()["severity"] == "high"
    assert update_response.json()["value"] == {"amount_mg": 200}

    delete_response = client.delete(f"/tags/{tag['id']}")
    assert delete_response.status_code == 204
    assert session.get(DailyContext, tag["id"]) is None


def test_tag_types_include_basic_manual_tags() -> None:
    response = TestClient(app).get("/tags/types")

    assert response.status_code == 200
    assert {"alcohol", "caffeine", "illness", "poor_sleep", "unusual_workout"}.issubset(
        set(response.json()["types"])
    )
