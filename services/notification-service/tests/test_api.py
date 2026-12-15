"""app/main.py: the HTTP API (health, auth, the user's own inbox only).

TestClient is used without a `with` block, so the lifespan (background workers, MongoDB indexes)
does not run.
"""
import time

import jwt
import pytest
from fastapi.testclient import TestClient

from app import main, store, workers

client = TestClient(main.app)


def bearer(sub="u1", role="patient", secret="unit-test-secret-not-used-anywhere-else", exp_in=300):
    token = jwt.encode({"sub": sub, "role": role, "exp": int(time.time()) + exp_in}, secret, algorithm="HS256")
    return {"Authorization": f"Bearer {token}"}


def test_live():
    r = client.get("/live")
    assert r.status_code == 200
    assert r.json() == {"service": "notification-service", "status": "ok"}


@pytest.mark.parametrize(
    ("mongo", "rabbit", "code", "status"),
    [(True, True, 200, "ok"), (False, True, 503, "degraded"), (True, False, 503, "degraded")],
)
def test_health(monkeypatch, mongo, rabbit, code, status):
    monkeypatch.setattr(store, "ping", lambda: mongo)
    if rabbit:
        workers.rabbitmq_connected.set()
    else:
        workers.rabbitmq_connected.clear()
    r = client.get("/health")
    assert r.status_code == code
    body = r.json()
    assert body["status"] == status
    assert body["checks"] == {"mongodb": "up" if mongo else "down", "rabbitmq": "up" if rabbit else "down"}
    workers.rabbitmq_connected.clear()


@pytest.mark.parametrize(
    "headers",
    [{}, {"Authorization": "Basic abc"}, bearer(secret="a-different-secret-of-32-bytes-or-more"), bearer(exp_in=-10)],
    ids=["no token", "not bearer", "wrong secret", "expired"],
)
def test_inbox_needs_a_valid_token(headers):
    assert client.get("/notifications", headers=headers).status_code == 401


def test_inbox_lists_only_the_users_own_notifications_newest_first(fake_notifications):
    r = client.get("/notifications", headers=bearer("u1"))
    assert r.status_code == 200
    assert [n["id"] for n in r.json()] == ["a3", "a2", "a1"]
    assert r.json()[0]["createdAt"] == "2026-12-15T09:03:00+00:00"


def test_inbox_unread_filter_and_limit(fake_notifications):
    r = client.get("/notifications?unread=true&limit=1", headers=bearer("u1"))
    assert [n["id"] for n in r.json()] == ["a3"]


def test_inbox_limit_is_validated(fake_notifications):
    assert client.get("/notifications?limit=500", headers=bearer("u1")).status_code == 422


def test_unread_count(fake_notifications):
    assert client.get("/notifications/unread-count", headers=bearer("u1")).json() == {"count": 2}
    assert client.get("/notifications/unread-count", headers=bearer("u2")).json() == {"count": 1}


def test_stats_is_admin_only():
    assert client.get("/notifications/stats", headers=bearer(role="patient")).status_code == 403


def test_mark_read_with_a_bad_id_is_404():
    r = client.patch("/notifications/not-an-object-id/read", headers=bearer())
    assert r.status_code == 404
    assert r.json() == {"detail": "Notification not found"}
