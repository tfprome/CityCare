"""Notification service (Python / FastAPI / MongoDB).

HTTP API for the in-app inbox, plus two background workers started on boot.
"""
import logging
import threading
from contextlib import asynccontextmanager

import jwt
from bson import ObjectId
from bson.errors import InvalidId
from fastapi import Depends, FastAPI, Header, HTTPException, Query
from fastapi.responses import JSONResponse, Response

from . import config, store, workers
from .logger import setup_logging
from .metrics import RequestMiddleware, metrics_response
from .workers import run_consumer, run_reminders

setup_logging()
log = logging.getLogger("notification-service")


@asynccontextmanager
async def lifespan(_app: FastAPI):
    store.ensure_indexes()
    stop = threading.Event()
    threads = [
        threading.Thread(target=run_consumer, args=(stop,), name="event-consumer", daemon=True),
        threading.Thread(target=run_reminders, args=(stop,), name="reminder-job", daemon=True),
    ]
    for t in threads:
        t.start()
    log.info("background workers started")
    yield
    # Graceful shutdown (SIGTERM): uvicorn has already stopped taking requests and
    # finished the ones in flight. Stop the workers, then close MongoDB.
    log.info("SIGTERM received, shutting down")
    stop.set()
    for t in threads:
        t.join(timeout=5)
    log.info("AMQP channel closed")  # the consumer closes its RabbitMQ connection when it stops
    store.close()
    log.info("MongoDB connection closed")


app = FastAPI(title="Notification Service", version="1.0.0", lifespan=lifespan)
# Request id, metrics and the access line for every request (app/metrics.py).
app.add_middleware(RequestMiddleware)


def current_user(authorization: str = Header(default="")) -> dict:
    if not authorization.startswith("Bearer "):
        raise HTTPException(401, "Missing bearer token")
    try:
        payload = jwt.decode(authorization[7:], config.JWT_SECRET, algorithms=["HS256"])
    except jwt.PyJWTError:
        raise HTTPException(401, "Invalid or expired token") from None
    return {"id": payload["sub"], "role": payload.get("role")}


def _oid(value: str) -> ObjectId:
    try:
        return ObjectId(value)
    except (InvalidId, TypeError):
        raise HTTPException(404, "Notification not found") from None


@app.get("/live")
def live():
    """Liveness: the process is up and answering. No dependency checks."""
    return {"service": "notification-service", "status": "ok"}


@app.get("/metrics", include_in_schema=False)
def metrics():
    """Prometheus metrics, scraped from inside the cluster (the gateway never forwards /metrics)."""
    body, content_type = metrics_response()
    return Response(body, media_type=content_type)


@app.get("/health")
def health():
    """Readiness: checks MongoDB and RabbitMQ. 503 if either is down."""
    checks = {
        "mongodb": "up" if store.ping() else "down",
        "rabbitmq": "up" if workers.rabbitmq_connected.is_set() else "down",
    }
    healthy = all(v == "up" for v in checks.values())
    return JSONResponse(
        status_code=200 if healthy else 503,
        content={"service": "notification-service", "status": "ok" if healthy else "degraded", "checks": checks},
    )


@app.get("/notifications")
def list_notifications(
    user: dict = Depends(current_user),
    unread: bool = False,
    limit: int = Query(50, ge=1, le=200),
):
    query = {"userId": user["id"]}
    if unread:
        query["read"] = False
    docs = store.notifications.find(query).sort("createdAt", -1).limit(limit)
    return [store.serialize(d) for d in docs]


@app.get("/notifications/unread-count")
def unread_count(user: dict = Depends(current_user)):
    return {"count": store.notifications.count_documents({"userId": user["id"], "read": False})}


@app.post("/notifications/read-all")
def read_all(user: dict = Depends(current_user)):
    res = store.notifications.update_many({"userId": user["id"], "read": False}, {"$set": {"read": True}})
    return {"updated": res.modified_count}


@app.get("/notifications/stats")
def stats(user: dict = Depends(current_user)):
    if user["role"] != "admin":
        raise HTTPException(403, "Forbidden")
    by_type = store.notifications.aggregate([{"$group": {"_id": "$type", "count": {"$sum": 1}}}])
    by_email = store.notifications.aggregate([{"$group": {"_id": "$emailStatus", "count": {"$sum": 1}}}])
    return {
        "total": store.notifications.estimated_document_count(),
        "byType": {d["_id"]: d["count"] for d in by_type},
        "emailStatus": {d["_id"]: d["count"] for d in by_email},
    }


@app.patch("/notifications/{notification_id}/read")
def mark_read(notification_id: str, user: dict = Depends(current_user)):
    res = store.notifications.find_one_and_update(
        {"_id": _oid(notification_id), "userId": user["id"]},
        {"$set": {"read": True}},
        return_document=True,
    )
    if not res:
        raise HTTPException(404, "Notification not found")
    return store.serialize(res)
