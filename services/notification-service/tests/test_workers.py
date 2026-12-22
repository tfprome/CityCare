"""The event consumer must keep retrying whatever the connection error is.

Found by the PROD rabbitmq failure drill (#661117): while rabbitmq-0 was replaced, the name rabbitmq
did not resolve (headless Service), pika raised socket.gaierror, the consumer thread died, and /health
stayed 503 until the pod was restarted by hand.
"""
import socket
import threading

import pytest
from pika.exceptions import AMQPConnectionError

from app import workers


@pytest.mark.parametrize(
    "error",
    [socket.gaierror(-2, "Name or service not known"), AMQPConnectionError("refused"), ConnectionResetError()],
    ids=["dns", "amqp", "reset"],
)
def test_consumer_retries_after_any_connection_error(monkeypatch, error):
    stop = threading.Event()
    calls = []

    def connect(_params):
        calls.append(1)
        if len(calls) == 3:
            stop.set()
        raise error

    monkeypatch.setattr(workers.pika, "BlockingConnection", connect)
    monkeypatch.setattr(stop, "wait", lambda _s: None)  # no 3 s pause in the test

    workers.run_consumer(stop)  # returns once stopped; before the fix, a gaierror escaped here

    assert len(calls) == 3
    assert not workers.rabbitmq_connected.is_set()
