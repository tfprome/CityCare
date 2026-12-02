# ARD-004 · Appointment service

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
This service runs the clinic's day:
- **The doctor directory:** specialty, fee and working hours for each doctor.
- **Free slots:** working out which times are still open.
- **Booking:** done by patients themselves or by reception on their behalf.
- **Cancellations and no-shows.**
- **Completing visits:** recording the diagnosis and prescription.

The hardest rule is that **two people must never book the same doctor at the same time**, even if they press "Book" in the same instant.

**Why a separate service:** scheduling is the busiest part of the system and has the strictest consistency rule. Keeping it alone lets us tune, scale and release it without touching medical files or money. Booking also has clear boundaries: it *asks* patient-service whether a patient exists and *tells* billing, through an event, when a visit is completed.

## 3. Decision

| Layer | Choice |
|---|---|
| Language and runtime | Node.js 22 |
| Web framework | Express 4 |
| Database | **MySQL 8.4**, database `hcm_appointments`, through `mysql2` (connection pool) |
| Booking safety | A **transaction** with `SELECT … FOR UPDATE` on the doctor row, plus clash checks before the insert |
| Calls out (HTTP, shared internal key) | patient-service (check the patient exists, add visit records) and auth-service (load the doctor list) |
| Events consumed | `user.registered` and `user.status_changed` (add or deactivate doctors) |
| Events published | `appointment.booked`, `appointment.cancelled`, `appointment.no_show`, `appointment.completed` |
| Port | 4003 |

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **MongoDB** (like the patient service) | Preventing double-booking needs "check the slot is free, then insert" to happen as one unit, while other bookings wait. MySQL does this simply and reliably with row locks. In MongoDB it needs multi-document transactions on a replica set, which is more setup and more for a reader to reason about. |
| **PostgreSQL** | Just as suitable technically. MySQL was chosen so one relational engine serves both relational services (this one and billing) with one backup and restore procedure, and MySQL 8.4 LTS is light enough for the shared 4 GB server. |
| **A unique index on (doctor, date, time) only** | It blocks exact duplicates, but cancelled appointments must free their slot. Status-aware rules (only `booked` rows clash, and a patient can't hold two bookings at the same time) are clearer as checks inside a locked transaction. |
| **Copying doctors live from auth on every request** | Every page listing doctors would depend on auth-service being up. Keeping a local copy, updated by events and a periodic re-sync, keeps booking working if auth is briefly down. |

## 5. Why this stack
- **Correctness under concurrency.** Booking runs in a transaction (`services/appointment-service/src/routes/appointments.js:169-194`):
  1. Lock the doctor row with `FOR UPDATE`, so other bookings for that doctor wait.
  2. Check the time is one of the doctor's slots.
  3. Check that no other `booked` appointment holds that slot.
  4. Check the patient has no other booking at that time.
  5. Insert the appointment and commit.

  Two simultaneous requests are processed one after the other: one succeeds and the other gets "That slot has just been taken".
- **The data is relational.** Doctors have many appointments, and lists are filtered by doctor, date and status. That is exactly what SQL and indexes are good at.
- **The doctor directory stays available.** Doctors are copied into a local `doctors` table from auth events, plus a periodic `syncFromAuth` that catches any events missed while the service was down (`src/doctors.js`, `src/index.js`).
- **An `updated_at` column** on appointments supports the daily incremental export for the business report (must-have 8).
- **Node.js and Express** keep one toolchain across the Node services.

## 6. Consequences
**Positive**
- No double-bookings, by design rather than by luck.
- Booking keeps working if auth-service is briefly down.
- Completing a visit automatically triggers billing and the patient's notifications through events.

**Negative, and how it's handled**
- **Patient name and email are copied onto each appointment,** so lists don't need to call patient-service. That is duplicated personal data: it must be masked before the analytics export, and it can go stale if a patient changes their name.
- **The doctor list is a copy.** If an event is missed it is briefly out of date until the next re-sync (every 5 minutes by default).
  - Copies are keyed by the auth user ID, so two different auth databases feeding one MySQL create duplicate doctors.
  - This happened on 2 Dec 2026, when a local copy and the Docker copy shared MySQL. Rule: one MySQL per environment.
- **Locking the doctor row serialises bookings for the same doctor.** That's fine at clinic scale, where it means a few bookings per second at most.

## 7. Links
- ARD-002 Auth (doctor source), ARD-003 Patient (existence check, visit records), ARD-005 Billing (consumes `appointment.completed`), ARD-006 Notification, ARD-008 Messaging.
- Data Engineering guideline §1 (incremental export by `updated_at`) and §5 (mask personal data).
