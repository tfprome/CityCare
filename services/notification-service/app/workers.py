"""Background workers running alongside the API:
 * consumer  - reads domain events from RabbitMQ and dispatches them to handlers
 * reminders - periodically asks appointment-service for upcoming visits and sends reminders
"""
import json
import logging
import threading

import httpx
import pika
from pika.exceptions import AMQPError

from . import config
from .handlers import HANDLERS, send_reminder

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

            for method, _props, body in channel.consume(config.QUEUE, inactivity_timeout=1):
                if stop.is_set():
                    break
                if method is None:
                    continue
                key = method.routing_key
                try:
                    envelope = json.loads(body)
                    handler = HANDLERS.get(key)
                    if handler:
                        log.info("<- %s", key)
                        handler(envelope["data"])
                    channel.basic_ack(method.delivery_tag)
                except Exception:
                    log.exception("handler failed for %s", key)
                    # retry once, then drop
                    channel.basic_nack(method.delivery_tag, requeue=not method.redelivered)
        except AMQPError as exc:
            log.warning("RabbitMQ unavailable (%s), retrying in 3s", exc.__class__.__name__)
            stop.wait(3)
        finally:
            rabbitmq_connected.clear()
            if connection and connection.is_open:
                try:
                    connection.close()
                except Exception:
                    pass


def run_reminders(stop: threading.Event) -> None:
    url = f"{config.APPOINTMENT_SERVICE_URL}/internal/appointments/upcoming"
    headers = {"x-internal-key": config.INTERNAL_API_KEY}
    stop.wait(10)  # give other services time to boot
    while not stop.is_set():
        try:
            # Direct call: Python service -> Node appointment-service.
            resp = httpx.get(url, params={"hours": config.REMINDER_HOURS}, headers=headers, timeout=10)
            resp.raise_for_status()
            sent = sum(1 for appt in resp.json() if send_reminder(appt))
            if sent:
                log.info("reminder job: sent %d reminder(s)", sent)
        except Exception as exc:
            log.warning("reminder job failed: %s", exc)
        stop.wait(config.REMINDER_INTERVAL_SECONDS)
