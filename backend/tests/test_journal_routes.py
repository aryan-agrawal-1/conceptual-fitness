from __future__ import annotations

from fastapi.testclient import TestClient

from app.main import app


def test_catalogue_endpoint_is_authenticated_versioned_and_retryable(make_user, signed_in, caplog):
    assert TestClient(app).get("/journal/catalogue").status_code == 401
    user = make_user("journal@example.com")
    client = signed_in(user)

    first = client.get("/journal/catalogue")
    assert first.status_code == 200
    assert first.json() == client.get("/journal/catalogue?version=1").json()
    assert len(first.json()["behaviours"]) == 27
    assert first.json()["version"] == first.json()["schema_version"] == 1
    assert first.json()["observation_schema"]["discriminator"]["propertyName"] == "kind"
    assert client.get("/journal/catalogue?version=2").status_code == 404
    assert client.get("/journal/catalogue?version=0").status_code == 422
    assert client.get("/journal/catalogue?version=no").status_code == 422
    assert client.get("/journal/catalogue").json() == first.json()
    assert "reason=unsupported_version" in caplog.text
    assert user.email not in caplog.text
