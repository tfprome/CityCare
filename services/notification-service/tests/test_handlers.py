"""app/handlers.py: events become in-app notifications and emails, exactly once."""
import pytest

from app import handlers


@pytest.fixture
def calls(monkeypatch):
    """Replaces the store and the mailer; records what the handlers asked them to do."""
    rec = {"created": [], "emails": [], "status": [], "duplicate_keys": set(), "mail_error": None}

    def create(**kw):
        if kw["dedup_key"] in rec["duplicate_keys"]:
            return None
        rec["created"].append(kw)
        return {"_id": len(rec["created"]), **kw}

    def send(to, subject, body):
        if rec["mail_error"]:
            raise rec["mail_error"]
        rec["emails"].append((to, subject))

    monkeypatch.setattr(handlers.store, "create", create)
    monkeypatch.setattr(handlers.store, "set_email_status", lambda _id, s, err=None: rec["status"].append((_id, s, err)))
    monkeypatch.setattr(handlers.mailer, "send", send)
    return rec


def test_fmt_date():
    assert handlers._fmt_date("2026-12-17") == "Thu, 17 Dec 2026"
    assert handlers._fmt_date("not a date") == "not a date"
    assert handlers._fmt_date(None) == "None"


def test_money():
    assert handlers._money(1500) == "BDT 1,500.00"
    assert handlers._money("99.5") == "BDT 99.50"


def _notify(**over):
    args = dict(dedup_key="k1", user_id="u1", email="p@x.test", type_="t", title="Hi", message="m")
    return handlers.notify(**{**args, **over})


def test_notify_creates_and_emails(calls):
    assert _notify() is True
    assert calls["emails"] == [("p@x.test", "Hi")]
    assert calls["status"] == [(1, "sent", None)]


def test_notify_duplicate_is_ignored_and_not_emailed_again(calls):
    calls["duplicate_keys"].add("k1")
    assert _notify() is False
    assert calls["created"] == [] and calls["emails"] == []


def test_notify_without_email_only_creates_the_inbox_item(calls):
    assert _notify(email=None) is True
    assert len(calls["created"]) == 1
    assert calls["emails"] == [] and calls["status"] == []


def test_notify_email_failure_keeps_the_notification(calls):
    calls["mail_error"] = OSError("smtp down")
    assert _notify() is True
    assert len(calls["created"]) == 1
    assert calls["status"] == [(1, "failed", "smtp down")]


BOOKED = {
    "appointmentId": 42,
    "patientUserId": "p1",
    "patientEmail": "p@x.test",
    "patientName": "Pat",
    "doctorUserId": "d1",
    "doctorName": "Dr Ayesha",
    "specialty": "Cardiology",
    "date": "2026-12-17",
    "startTime": "10:30",
    "fee": 1500,
}


def test_appointment_booked_notifies_patient_and_doctor(calls):
    handlers.on_appointment_booked(BOOKED)
    keys = [c["dedup_key"] for c in calls["created"]]
    assert keys == ["booked:42:patient", "booked:42:doctor"]
    patient = calls["created"][0]
    assert "Thu, 17 Dec 2026 at 10:30" in patient["message"]
    assert "BDT 1,500.00" in patient["message"]
    # No doctorEmail in the event: the doctor gets the in-app alert only.
    assert calls["emails"] == [("p@x.test", "Appointment confirmed")]


def test_appointment_booked_twice_sends_nothing_new(calls):
    handlers.on_appointment_booked(BOOKED)
    calls["duplicate_keys"].update({"booked:42:patient", "booked:42:doctor"})
    handlers.on_appointment_booked(BOOKED)  # RabbitMQ redelivery
    assert len(calls["created"]) == 2
    assert len(calls["emails"]) == 1
