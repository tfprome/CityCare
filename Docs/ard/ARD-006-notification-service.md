# ARD-006 · Notification service

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
People need to be told things:
- a booking was confirmed or cancelled,
- an invoice was raised or paid,
- a payment failed,
- a visit is tomorrow.

These messages appear in an **in-app inbox** and are sent by **email**. A **reminder** must go out about 24 hours before every visit, without anyone pressing a button.

None of this should slow down the action that caused it. A patient booking a slot should not wait for an email server.

**Why a separate service:** notifications react to events from every other service. Putting them in one place:
- keeps email settings and message wording out of the business services,
- lets a slow or broken mail server fail *here* without breaking bookings or payments,
- gives the system its required **background job** (the reminder scheduler).

## 3. Decision

| Layer | Choice |
|---|---|
| Language and runtime | **Python 3.12** |
| Web framework | **FastAPI**, served by Uvicorn |
| Database | **MongoDB**, database `hcm_notifications`, through `pymongo` |
| Event consumer | `pika`, consuming RabbitMQ queue `notification-service.events` (ARD-008) |
| Scheduled job | A reminder thread that asks appointment-service (over HTTP, with `httpx`) for upcoming visits every 60 seconds |
| Email | SMTP. In DEV this goes to MailHog, a local catcher that shows every email in a browser. |
| Token check | `PyJWT`, with the same `JWT_SECRET` as the other services |
| Port | 5000 |

The API, the event consumer and the reminder job run in **one process**. The two workers run as background threads started when the service starts (`services/notification-service/app/main.py`, `app/workers.py`).

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **Another Node.js service** | It would work, but the brief requires **more than one programming language**. A self-contained service that mostly reacts to events and runs a scheduler is the safest place for the second language, because nothing else depends on its code. |
| **Flask / Django** (Python) | Flask has no built-in validation or API docs. Django brings an ORM and admin built for relational databases, which is heavy for a small MongoDB-backed service. FastAPI is small, typed, fast and generates API docs automatically. |
| **Celery + Celery Beat** for the reminders | The standard Python job system, but it needs its own broker setup, worker processes and scheduler process. That is three more things to run on a 4 GB server, for one job that runs every minute. |
| **A Kubernetes CronJob** for the reminders | A good option later, but a pod starting every minute costs more than a sleeping thread. Keeping it in-process also works the same way in Docker Compose. |
| **MySQL for notifications** | Notifications are independent records with a free-form `meta` field that differs by type (appointment details, invoice totals). A document database fits that, and there are no joins. |
| **Sending email directly from each service** | Every service would need SMTP settings and templates, and a mail outage would break bookings and payments. |

## 5. Why this stack
- **Python meets the two-language requirement** in a service whose boundaries are clear: it only *consumes* events and *reads* one internal API.
- **FastAPI** is lightweight, has clear request validation and auto-generated docs, and starts fast in a slim image (149 MB).
- **MongoDB fits.** Each notification is one document with a type-specific `meta`. Queries are simple ("my inbox, newest first") and served by an index on `userId` + `createdAt` (`app/store.py`).
- **Handling an event twice is harmless.** Each notification has a `dedupKey` with a unique index. If RabbitMQ delivers a message again, or the reminder scan sees the same visit twice, the second insert is ignored. **Nobody gets duplicate emails or duplicate reminders.**
- **Survives outages.** The consumer reconnects to RabbitMQ automatically, and a failed email is recorded on the notification (`emailStatus`) instead of crashing the service.

## 6. Consequences
**Positive**
- The actions that trigger notifications are never slowed or broken by email problems.
- All wording and email settings live in one place.
- It provides the system's background work: the event consumer and the scheduled reminders.

**Negative, and how it's handled**
- **The API and workers share one process.** They scale together, and with 2 replicas both would run the reminder scan. The `dedupKey` prevents duplicate reminders, so it is safe. The upgrade is a separate worker Deployment.
- **A second language means a second toolchain:** pip, a Python base image and Python tests. This is accepted, because the brief requires it.
- **The reminder job depends on appointment-service.** If it is down, that minute's scan is skipped and the next scan catches up, because reminders are deduplicated.
- **In PROD, real email needs an SMTP provider,** which the engagement does not allow. MailHog stays in DEV. Platform alerts use AWS SNS instead (must-have 5).

## 7. Links
- ARD-002, ARD-004 and ARD-005 produce the events it consumes. ARD-008 Messaging.
- Handbook §3.1 (two languages, background job) and must-have 5 (alerts).
