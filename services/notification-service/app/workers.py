"""Background workers running alongside the API:
 * consumer  - reads domain events from RabbitMQ and dispatches them to handlers
 * reminders - periodically asks appointment-service for upcoming visits and sends reminders
"""
import json
import logging
import threading
import uuid

import httpx
import pika

from . import config
from .handlers import HANDLERS, send_reminder
from .logger import accept_id, request_id_var
from .metrics import count_event

log = logging.getLogger("workers")

# Set while the event consumer holds an open RabbitMQ channel; read by /health.
rabbitmq_connected = threading.Event()


def run_consumer(stop: threading.Event) -> None:
    while not stop.is_set():
        connection = None
        rabbitmq_connected.clear()
        try:
            connection = pika.BlockingConnection(pika.URLParameters(config.RABBITMQ_URL))
            channel = connection.channel()
            channel.exchange_declare(config.EXCHANGE, exchange_type="topic", durable=True)
            channel.queue_declare(config.QUEUE, durable=True)
            for key in config.ROUTING_KEYS:
                channel.queue_bind(config.QUEUE, config.EXCHANGE, key)
            channel.basic_qos(prefetch_count=10)
            rabbitmq_connected.set()
            log.info("consuming %s", config.QUEUE)

            for method, props, body in channel.consume(config.QUEUE, inactivity_timeout=1):
                if stop.is_set():
                    break
                if method is None:
                    continue
                handle_message(channel, method, props, body)
        except Exception as exc:
            # Any error, not only AMQPError: an exception that leaves this loop ends the thread, and
            # /health stays 503 until the pod is restarted by hand. While rabbitmq-0 is replaced, its
            # headless Service has no address, so pika raises socket.gaierror, which is not an AMQPError.
            log.warning("RabbitMQ unavailable (%s: %s), retrying in 3s", exc.__class__.__name__, exc)
            stop.wait(3)
        finally:
            rabbitmq_connected.clear()
            if connection and connection.is_open:
                try:
                    connection.close()
                except Exception:
                    pass


def handle_message(channel, method, props, body) -> None:
    """Handles one event under the publisher's request id (a new one if it sent none)."""
    key = method.routing_key
    token = request_id_var.set(accept_id((props.headers or {}).get("x-request-id")))
    try:
        envelope = json.loads(body)
        handler = HANDLERS.get(key)
        if handler:
            log.info("<- %s", key, extra={"routing_key": key})
            handler(envelope["data"])
        channel.basic_ack(method.delivery_tag)
        count_event(key, "ok" if handler else "ignored")
    except Exception:
        # retry once, then drop
        retry = not method.redelivered
        log.exception("handler failed for %s", key, extra={"routing_key": key, "retry": retry})
        channel.basic_nack(method.delivery_tag, requeue=retry)
        count_event(key, "retry" if retry else "dropped")
    finally:
        request_id_var.reset(token)


def run_reminders(stop: threading.Event) -> None:
    url = f"{config.APPOINTMENT_SERVICE_URL}/internal/appointments/upcoming"
    stop.wait(10)  # give other services time to boot
    while not stop.is_set():
        # Each run has its own request id, sent to appointment-service, so both sides log the same id.
        run_id = f"reminders-{uuid.uuid4()}"
        token = request_id_var.set(run_id)
        headers = {"x-internal-key": config.INTERNAL_API_KEY, "x-request-id": run_id}
        try:
            # Direct call: Python service -> Node appointment-service.
            resp = httpx.get(url, params={"hours": config.REMINDER_HOURS}, headers=headers, timeout=10)
            resp.raise_for_status()
            sent = sum(1 for appt in resp.json() if send_reminder(appt))
            if sent:
                log.info("reminder job: sent %d reminder(s)", sent)
        except Exception as exc:
            log.warning("reminder job failed: %s", exc)
        finally:
            request_id_var.reset(token)
        stop.wait(config.REMINDER_INTERVAL_SECONDS)
