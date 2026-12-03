import os
from pathlib import Path

from dotenv import load_dotenv

# Load services/notification-service/.env if present (like the Node services' --env-file-if-exists).
# Real environment variables (e.g. from docker-compose) take precedence.
load_dotenv(Path(__file__).resolve().parent.parent / ".env", override=False)

_missing: list[str] = []


def _required(name: str) -> str:
    """Secrets and connection strings have no default: they must come from the environment."""
    value = os.getenv(name, "").strip()
    if not value:
        _missing.append(name)
    return value


MONGO_URI = _required("MONGO_URI")
RABBITMQ_URL = _required("RABBITMQ_URL")
JWT_SECRET = _required("JWT_SECRET")
INTERNAL_API_KEY = _required("INTERNAL_API_KEY")

if _missing:
    raise RuntimeError(f"Missing required environment variables: {', '.join(_missing)}")

APPOINTMENT_SERVICE_URL = os.getenv("APPOINTMENT_SERVICE_URL", "http://localhost:4003")

SMTP_HOST = os.getenv("SMTP_HOST", "localhost")
SMTP_PORT = int(os.getenv("SMTP_PORT", "1025"))
MAIL_FROM = os.getenv("MAIL_FROM", "CityCare Clinic <no-reply@citycare.local>")
CLINIC_NAME = os.getenv("CLINIC_NAME", "CityCare Clinic")

# Reminder job: look this many hours ahead, every N seconds.
REMINDER_HOURS = int(os.getenv("REMINDER_HOURS", "24"))
REMINDER_INTERVAL_SECONDS = int(os.getenv("REMINDER_INTERVAL_SECONDS", "60"))

EXCHANGE = "hcm.events"
QUEUE = "notification-service.events"
ROUTING_KEYS = [
    "user.registered",
    "appointment.booked",
    "appointment.cancelled",
    "appointment.completed",
    "appointment.no_show",
    "invoice.created",
    "invoice.paid",
    "payment.failed",
]
