"""Prometheus metrics and the per-request middleware.

The metric names and labels are the same as the Node services' src/lib/metrics.js, so one Grafana
dashboard and one set of alert rules fit every service:

    http_requests_total{service,method,route,status}
    http_request_duration_seconds{service,method,route,status}   (has a 0.5 s bucket: the SLO)
    events_consumed_total{service,routing_key,result}            ok | retry | dropped | ignored
    + the default Python process metrics

GET /metrics is scraped by Prometheus from inside the cluster; the gateway never forwards it.
route is the template ("/notifications/{notification_id}/read"), so ids never create new series.
"""
import logging
import time

from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from .logger import SERVICE, accept_id, request_id_var

log = logging.getLogger("access")

_LABELS = ["service", "method", "route", "status"]
HTTP_REQUESTS = Counter("http_requests_total", "HTTP requests handled, by route template and status code", _LABELS)
HTTP_DURATION = Histogram(
    "http_request_duration_seconds",
    "HTTP request duration in seconds, by route template and status code",
    _LABELS,
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10),
)
EVENTS_CONSUMED = Counter(
    "events_consumed_total",
    "Domain events consumed from RabbitMQ, by result (ok, retry, dropped, ignored)",
    ["service", "routing_key", "result"],
)

QUIET_PATHS = {"/live", "/health", "/metrics"}
_METHODS = {"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"}


def count_event(routing_key: str, result: str) -> None:
    EVENTS_CONSUMED.labels(SERVICE, routing_key, result).inc()


def metrics_response():
    """Body and content type for GET /metrics."""
    return generate_latest(), CONTENT_TYPE_LATEST


class RequestMiddleware:
    """Pure ASGI middleware (not BaseHTTPMiddleware, which breaks context variables).

    Takes the caller's x-request-id (or makes one), returns it in the response, sets it for the
    handler and its logs, counts the request and writes one access line.
    """

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)

        headers = dict(scope.get("headers") or [])
        request_id = accept_id(headers.get(b"x-request-id"))
        token = request_id_var.set(request_id)
        status = 500  # if the app raises before it answers
        start = time.perf_counter()

        async def send_with_id(message):
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
                message.setdefault("headers", [])
                message["headers"] = [*message["headers"], (b"x-request-id", request_id.encode())]
            await send(message)

        try:
            await self.app(scope, receive, send_with_id)
        finally:
            duration = time.perf_counter() - start
            path = scope["path"]
            # FastAPI puts the matched route in the scope; no match (404) means "unmatched".
            route = getattr(scope.get("route"), "path", None) or "unmatched"
            if path not in QUIET_PATHS:
                method = scope["method"] if scope["method"] in _METHODS else "OTHER"
                labels = (SERVICE, method, route, str(status))
                HTTP_REQUESTS.labels(*labels).inc()
                HTTP_DURATION.labels(*labels).observe(duration)
            level = logging.DEBUG if path in QUIET_PATHS else logging.ERROR if status >= 500 else logging.INFO
            log.log(
                level,
                "%s %s %s",
                scope["method"],
                path,
                status,
                extra={
                    "method": scope["method"],
                    "path": path,
                    "route": route,
                    "status": status,
                    "duration_ms": round(duration * 1000, 1),
                },
            )
            request_id_var.reset(token)
