"""Shared test setup.

app/config.py refuses to load without these variables, so dummy values are set before any test
imports the app. Nothing connects: MongoClient connects lazily, and the tests replace the store
and the mailer, so no MongoDB, RabbitMQ or SMTP server is needed.
"""
import os
from datetime import UTC, datetime

import pytest

os.environ["MONGO_URI"] = "mongodb://127.0.0.1:1/test"   # nothing listens on port 1
os.environ["RABBITMQ_URL"] = "amqp://test:test@127.0.0.1:1"
os.environ["JWT_SECRET"] = "unit-test-secret-not-used-anywhere-else"  # >= 32 bytes for HS256
os.environ["INTERNAL_API_KEY"] = "test-internal-key"


class FakeCursor(list):
    def sort(self, key, direction):
        return FakeCursor(sorted(self, key=lambda d: d[key], reverse=direction == -1))

    def limit(self, n):
        return FakeCursor(self[:n])


class FakeCollection:
    """The few pymongo collection methods the API uses, over a list of dicts (equality filters only)."""

    def __init__(self, docs):
        self.docs = docs

    def _match(self, query):
        return [d for d in self.docs if all(d.get(k) == v for k, v in query.items())]

    def find(self, query):
        return FakeCursor(self._match(query))

    def count_documents(self, query):
        return len(self._match(query))


def make_doc(_id, user_id, *, read=False, minute=0, type_="appointment"):
    return {
        "_id": _id,
        "userId": user_id,
        "type": type_,
        "title": f"title {_id}",
        "message": "msg",
        "meta": {},
        "read": read,
        "emailStatus": "sent",
        "createdAt": datetime(2026, 12, 15, 9, minute, tzinfo=UTC),
    }


@pytest.fixture
def fake_notifications(monkeypatch):
    from app import store

    coll = FakeCollection(
        [
            make_doc("a1", "u1", minute=1),
            make_doc("a2", "u1", minute=2, read=True),
            make_doc("a3", "u1", minute=3),
            make_doc("b1", "u2", minute=4),
        ]
    )
    monkeypatch.setattr(store, "notifications", coll)
    return coll
