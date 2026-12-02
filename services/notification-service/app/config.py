import os

MONGO_URI = os.getenv("MONGO_URI", "mongodb://localhost:27017/hcm_notifications")
RABBITMQ_URL = os.getenv("RABBITMQ_URL", "amqp://guest:guest@localhost:5672/")
JWT_SECRET = os.getenv("JWT_SECRET", "change-me")
INTERNAL_API_KEY = os.getenv("INTERNAL_API_KEY", "internal-dev-key")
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
