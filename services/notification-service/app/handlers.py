"""Turns domain events into notifications (in-app inbox + email)."""
import logging
from datetime import date

from . import mailer, store

log = logging.getLogger("handlers")


def _fmt_date(d: str) -> str:
    try:
        return date.fromisoformat(d).strftime("%a, %d %b %Y")
    except (TypeError, ValueError):
        return str(d)


def _money(v) -> str:
    return f"BDT {float(v):,.2f}"


def notify(*, dedup_key, user_id, email, type_, title, message, meta=None) -> bool:
    doc = store.create(dedup_key=dedup_key, user_id=user_id, email=email, type_=type_, title=title, message=message, meta=meta)
    if doc is None:
        log.info("duplicate %s ignored", dedup_key)
        return False
    if email:
        try:
            mailer.send(email, title, message)
            store.set_email_status(doc["_id"], "sent")
        except Exception as exc:  # email failure must not lose the in-app notification
            log.warning("email for notification %s failed: %s", doc["_id"], exc)
            store.set_email_status(doc["_id"], "failed", str(exc))
    return True


def _when(d) -> str:
    return f"{_fmt_date(d['date'])} at {d['startTime']}"


def on_user_registered(d):
    role_line = {
        "patient": "You can now book appointments, view your medical history and pay bills online.",
        "doctor": "Your doctor account is active. Log in to see your schedule and patients.",
    }.get(d.get("role"), f"Your {d.get('role')} account is ready.")
    notify(
        dedup_key=f"welcome:{d['userId']}",
        user_id=d["userId"],
        email=d.get("email"),
        type_="welcome",
        title="Welcome to the clinic portal",
        message=f"Hello {d['name']},\n\n{role_line}",
    )


def on_appointment_booked(d):
    notify(
        dedup_key=f"booked:{d['appointmentId']}:patient",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="appointment",
        title="Appointment confirmed",
        message=(
            f"Dear {d['patientName']},\n\nYour appointment with {d['doctorName']} ({d['specialty']}) is confirmed for "
            f"{_when(d)}.\nAppointment #: {d['appointmentId']}\nConsultation fee: {_money(d['fee'])}\n\n"
            "Please arrive 10 minutes early and bring any previous reports."
        ),
        meta={"appointmentId": d["appointmentId"]},
    )
    notify(
        dedup_key=f"booked:{d['appointmentId']}:doctor",
        user_id=d["doctorUserId"],
        email=d.get("doctorEmail"),
        type_="appointment",
        title="New appointment booked",
        message=f"{d['patientName']} booked {_when(d)}.\nReason: {d.get('reason') or 'not specified'}",
        meta={"appointmentId": d["appointmentId"]},
    )


def on_appointment_cancelled(d):
    by = d.get("cancelledBy") or "clinic"
    reason = f"\nReason: {d['cancelReason']}" if d.get("cancelReason") else ""
    notify(
        dedup_key=f"cancelled:{d['appointmentId']}:patient",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="appointment",
        title="Appointment cancelled",
        message=f"Your appointment with {d['doctorName']} on {_when(d)} was cancelled by the {by}.{reason}",
        meta={"appointmentId": d["appointmentId"]},
    )
    notify(
        dedup_key=f"cancelled:{d['appointmentId']}:doctor",
        user_id=d["doctorUserId"],
        email=None,  # in-app only for doctors
        type_="appointment",
        title="Appointment cancelled",
        message=f"{d['patientName']}'s appointment on {_when(d)} was cancelled by the {by}.{reason}",
        meta={"appointmentId": d["appointmentId"]},
    )


def on_appointment_completed(d):
    notify(
        dedup_key=f"completed:{d['appointmentId']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="visit",
        title="Visit summary available",
        message=f"Thank you for visiting {d['doctorName']}. Your diagnosis and prescription are now in your medical records.",
        meta={"appointmentId": d["appointmentId"]},
    )


def on_appointment_no_show(d):
    notify(
        dedup_key=f"noshow:{d['appointmentId']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="appointment",
        title="Missed appointment",
        message=(
            f"We missed you at your appointment with {d['doctorName']} on {_when(d)}. "
            "Please book a new time if you still need care."
        ),
        meta={"appointmentId": d["appointmentId"]},
    )


def on_invoice_created(d):
    notify(
        dedup_key=f"invoice:{d['invoiceId']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="billing",
        title=f"Invoice {d['invoiceNumber']} issued",
        message=(
            f"An invoice of {_money(d['total'])} for your visit with {d['doctorName']} is ready. "
            "You can pay online from the Billing page."
        ),
        meta={"invoiceId": d["invoiceId"]},
    )


def on_invoice_paid(d):
    notify(
        dedup_key=f"paid:{d['invoiceId']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="billing",
        title=f"Payment received for {d['invoiceNumber']}",
        message=f"We received {_money(d['amount'])} via {d['method']}.\nReference: {d['reference']}\n\nThank you.",
        meta={"invoiceId": d["invoiceId"]},
    )


def on_payment_failed(d):
    notify(
        dedup_key=f"payfail:{d['reference']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="billing",
        title=f"Payment failed for {d['invoiceNumber']}",
        message=f"Your payment of {_money(d['amount'])} could not be completed: {d.get('reason')}. Please try another card.",
        meta={"invoiceId": d["invoiceId"]},
    )


def send_reminder(d):
    return notify(
        dedup_key=f"reminder:{d['appointmentId']}",
        user_id=d["patientUserId"],
        email=d["patientEmail"],
        type_="reminder",
        title="Appointment reminder",
        message=f"Reminder: you have an appointment with {d['doctorName']} ({d['specialty']}) on {_when(d)}.",
        meta={"appointmentId": d["appointmentId"]},
    )


HANDLERS = {
    "user.registered": on_user_registered,
    "appointment.booked": on_appointment_booked,
    "appointment.cancelled": on_appointment_cancelled,
    "appointment.completed": on_appointment_completed,
    "appointment.no_show": on_appointment_no_show,
    "invoice.created": on_invoice_created,
    "invoice.paid": on_invoice_paid,
    "payment.failed": on_payment_failed,
}
