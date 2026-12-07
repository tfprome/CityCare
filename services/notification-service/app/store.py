"""MongoDB persistence for notifications (the in-app inbox + email delivery log)."""
from datetime import datetime, timezone

import pymongo
from pymongo import ASCENDING, DESCENDING, MongoClient
from pymongo.errors import DuplicateKeyError

from . import config

_client = MongoClient(config.MONGO_URI, serverSelectionTimeoutMS=5000, tz_aware=True)
db = _client.get_default_database()
notifications = db["notifications"]


def ping(timeout_s: float = 2.0) -> bool:
    """True if MongoDB answers a ping within timeout_s (covers server selection too)."""
    try:
        with pymongo.timeout(timeout_s):
            _client.admin.command("ping")
        return True
    except Exception:
        return False


def close() -> None:
    """Close the MongoDB client (graceful shutdown)."""
    _client.close()


def ensure_indexes() -> None:
    notifications.create_index([("userId", ASCENDING), ("createdAt", DESCENDING)])
    # Dedup key makes event handling idempotent (RabbitMQ redeliveries, repeated reminder scans).
    notifications.create_index("dedupKey", unique=True)


def create(*, dedup_key: str, user_id: str, email: str | None, type_: str, title: str, message: str, meta: dict | None = None):
    """Insert a notification; returns the document, or None if it already existed."""
    doc = {
        "dedupKey": dedup_key,
        "userId": user_id,
        "email": email,
        "type": type_,
        "title": title,
        "message": message,
        "meta": meta or {},
        "read": False,
        "emailStatus": "pending" if email else "skipped",
        "createdAt": datetime.now(timezone.utc),
    }
    try:
        notifications.insert_one(doc)
    except DuplicateKeyError:
        return None
    return doc


def set_email_status(doc_id, status: str, error: str | None = None) -> None:
    notifications.update_one({"_id": doc_id}, {"$set": {"emailStatus": status, "emailError": error}})


def serialize(doc: dict) -> dict:
    return {
        "id": str(doc["_id"]),
        "type": doc["type"],
        "title": doc["title"],
        "message": doc["message"],
        "meta": doc.get("meta", {}),
        "read": doc.get("read", False),
        "emailStatus": doc.get("emailStatus"),
        "createdAt": doc["createdAt"].isoformat(),
    }
