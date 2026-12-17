"""app/logger.py and app/metrics.py: request ids, JSON log lines and the Prometheus metrics.

The metric names and labels must match the Node services', so one dashboard fits all.
"""
import json
import logging
import sys
import time
from types import SimpleNamespace

import jwt
import pytest
from fastapi.testclient import TestClient
from prometheus_client import REGISTRY

from app import main, workers
from app.logger import JsonFormatter, request_id_var
from app.metrics import EVENTS_CONSUMED

client = TestClient(main.app)


def bearer():
    token = jwt.encode({"sub": "u1", "role": "patient", "exp": int(time.time()) + 300},
                       "unit-test-secret-not-used-anywhere-else", algorithm="HS256")
    return {"Authorization": f"Bearer {token}"}


def count(route: str, status: str, method: str = "GET") -> float:
    labels = {"service": "notification-service", "method": method, "route": route, "status": status}
    return REGISTRY.get_sample_value("http_requests_total", labels) or 0.0


# ---------------------------------------------------------------- request ids


def test_new_request_id_when_none_sent():
    r = client.get("/live")
    assert len(r.headers["x-request-id"]) == 36


def test_valid_request_id_is_kept():
    r = client.get("/live", headers={"x-request-id": "nginx-abc123"})
    assert r.headers["x-request-id"] == "nginx-abc123"


@pytest.mark.parametrize("bad", ["two words", "x" * 200])
def test_invalid_request_id_is_replaced(bad):
    assert client.get("/live", headers={"x-request-id": bad}).headers["x-request-id"] != bad


def test_handler_logs_carry_the_request_id(monkeypatch):
    seen = {}

    @main.app.get("/_test/request-id")
    def probe():
        seen["id"] = request_id_var.get()
        return {}

    try:
        client.get("/_test/request-id", headers={"x-request-id": "req-77"})
    finally:
        main.app.router.routes.pop()
    assert seen["id"] == "req-77"
    assert request_id_var.get() is None  # reset after the request


# ---------------------------------------------------------------- JSON lines


def _format(msg, *args, exc_info=None, **extra):
    record = logging.LogRecord("test", logging.WARNING, __file__, 1, msg, args, exc_info)
    record.__dict__.update(extra)
    return json.loads(JsonFormatter().format(record))


def test_json_line_has_the_standard_fields():
    token = request_id_var.set("log-1")
    try:
        entry = _format("hello %s", "world", routing_key="user.registered")
    finally:
        request_id_var.reset(token)
    assert entry["level"] == "warn"  # the Node services' name for WARNING
    assert entry["service"] == "notification-service"
    assert entry["request_id"] == "log-1"
    assert entry["msg"] == "hello world"
    assert entry["routing_key"] == "user.registered"
    assert entry["time"].endswith("Z")


def test_exception_goes_under_err_with_its_stack():
    try:
        raise ValueError("broken")
    except ValueError:
        entry = _format("failed", exc_info=sys.exc_info())
    assert entry["err"]["name"] == "ValueError"
    assert entry["err"]["message"] == "broken"
    assert "Traceback" in entry["err"]["stack"]
    assert "request_id" not in entry


def test_extra_fields_cannot_overwrite_the_standard_ones():
    entry = _format("m", service="fake", other=1)
    assert entry["service"] == "notification-service"
    assert entry["other"] == 1


# ---------------------------------------------------------------- metrics


def test_requests_are_counted_by_route_template():
    route = "/notifications/{notification_id}/read"
    before = count(route, "404", "PATCH")
    client.patch("/notifications/bad-id-1/read", headers=bearer())  # not an ObjectId: 404
    client.patch("/notifications/bad-id-2/read", headers=bearer())
    assert count(route, "404", "PATCH") == before + 2


def test_unknown_paths_are_unmatched_and_probes_are_not_counted():
    before = count("unmatched", "404")
    client.get("/nope/123")
    assert count("unmatched", "404") == before + 1
    client.get("/live")
    assert count("/live", "200") == 0


def test_metrics_endpoint_speaks_prometheus_with_the_node_names():
    client.get("/nope")
    r = client.get("/metrics")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    assert 'http_requests_total{method="GET",route="unmatched",service="notification-service",status="404"}' in r.text
    assert 'http_request_duration_seconds_bucket{le="0.5"' in r.text
    assert "process_cpu_seconds_total" in r.text


# ---------------------------------------------------------------- RabbitMQ messages


class FakeChannel:
    def __init__(self):
        self.acked, self.nacked = [], []

    def basic_ack(self, tag):
        self.acked.append(tag)

    def basic_nack(self, tag, requeue):
        self.nacked.append((tag, requeue))


def _consumed(key, result):
    return EVENTS_CONSUMED.labels("notification-service", key, result)._value.get()


def test_event_is_handled_under_the_publishers_request_id(monkeypatch):
    seen = {}
    monkeypatch.setitem(workers.HANDLERS, "user.registered", lambda data: seen.update(id=request_id_var.get(), data=data))
    before = _consumed("user.registered", "ok")
    ch = FakeChannel()
    method = SimpleNamespace(routing_key="user.registered", delivery_tag=1, redelivered=False)
    props = SimpleNamespace(headers={"x-request-id": "booking-5"})
    workers.handle_message(ch, method, props, json.dumps({"data": {"userId": "u1"}}).encode())
    assert seen == {"id": "booking-5", "data": {"userId": "u1"}}
    assert ch.acked == [1]
    assert _consumed("user.registered", "ok") == before + 1
    assert request_id_var.get() is None


def test_failed_event_is_retried_once_then_dropped(monkeypatch):
    def boom(_data):
        raise RuntimeError("handler broke")

    monkeypatch.setitem(workers.HANDLERS, "invoice.paid", boom)
    ch = FakeChannel()
    props = SimpleNamespace(headers=None)
    retry_before, drop_before = _consumed("invoice.paid", "retry"), _consumed("invoice.paid", "dropped")
    for tag, redelivered in [(1, False), (2, True)]:
        method = SimpleNamespace(routing_key="invoice.paid", delivery_tag=tag, redelivered=redelivered)
        workers.handle_message(ch, method, props, b'{"data": {}}')
    assert ch.nacked == [(1, True), (2, False)]
    assert _consumed("invoice.paid", "retry") == retry_before + 1
    assert _consumed("invoice.paid", "dropped") == drop_before + 1
