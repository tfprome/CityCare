"""Structured logs: one JSON object per line, the same shape as the Node services' src/lib/logger.js.

    {"time": "...", "level": "info", "service": "notification-service", "request_id": "...", "msg": "..."}

The request id lives in a context variable. It is set for each HTTP request (from x-request-id, see
app/metrics.py), for each RabbitMQ message (from the publisher's header) and for each reminder run,
so one id follows a booking from nginx through the gateway, appointment-service and the event to here.
Extra keys passed with `log.info("...", extra={"routing_key": key})` become fields of the line.
LOG_LEVEL=debug|info|warning|error (default info).
"""
import json
import logging
import os
import re
import sys
import uuid
from contextvars import ContextVar
from datetime import UTC, datetime

SERVICE = "notification-service"

request_id_var: ContextVar[str | None] = ContextVar("request_id", default=None)

# An incoming id is kept only if it looks like an id: a client can't inject log lines or huge values.
_VALID_ID = re.compile(r"^[\w.:-]{1,128}$")


def accept_id(value) -> str:
    """The given id if it is valid, else a new UUID."""
    if isinstance(value, bytes):
        value = value.decode("ascii", "replace")
    return value if isinstance(value, str) and _VALID_ID.match(value) else str(uuid.uuid4())


# Attributes every LogRecord has; anything else on a record came from extra= and is logged as a field.
_STANDARD = set(logging.makeLogRecord({}).__dict__) | {"message", "asctime", "taskName"}
_LEVELS = {"WARNING": "warn", "CRITICAL": "error"}


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "time": datetime.fromtimestamp(record.created, UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "level": _LEVELS.get(record.levelname, record.levelname.lower()),
            "service": SERVICE,
        }
        request_id = request_id_var.get()
        if request_id:
            entry["request_id"] = request_id
        entry["msg"] = record.getMessage()
        entry["logger"] = record.name
        if record.exc_info and record.exc_info[0]:
            exc = record.exc_info[1]
            entry["err"] = {"name": type(exc).__name__, "message": str(exc), "stack": self.formatException(record.exc_info)}
        for key, value in record.__dict__.items():
            if key not in _STANDARD and key not in entry and not key.startswith("_"):
                entry[key] = value
        return json.dumps(entry, default=str)


def setup_logging() -> None:
    """Send every log line, uvicorn's included, through the JSON formatter on stdout.

    uvicorn's own access log is turned off: app/metrics.py writes one access line per request, with
    the request id and route template.
    """
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
    for name in ("uvicorn", "uvicorn.error"):
        logging.getLogger(name).handlers = []
        logging.getLogger(name).propagate = True
    logging.getLogger("uvicorn.access").disabled = True
    # httpx logs every request at INFO; the reminder job's calls are not worth a line each.
    logging.getLogger("httpx").setLevel(logging.WARNING)
