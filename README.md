# CityCare — Hospital & Clinic Management System

A microservice-based clinic platform. Patients register, book doctors and pay bills online. Doctors run their daily schedule and write visit notes. Front-desk staff book on behalf of patients and take payments. Admins manage staff and watch clinic-wide numbers.

## Architecture

```
                    ┌──────────────────────┐
  Browser ────────▶ │  frontend (React)    │  :3000  (nginx, proxies /api)
                    └─────────┬────────────┘
                              ▼
                    ┌──────────────────────┐
                    │  api-gateway (Node)  │  :8000  routing · CORS · rate limiting
                    └─────────┬────────────┘
        ┌──────────────┬──────┴───────┬───────────────┬────────────────────┐
        ▼              ▼              ▼               ▼                    ▼
  auth-service   patient-service  appointment-svc  billing-service   notification-service
  Node/Express   Node/Express     Node/Express     Node/Express      Python/FastAPI
  MongoDB        MongoDB          MySQL            MySQL             MongoDB
  hcm_auth       hcm_patients     hcm_appointments hcm_billing       hcm_notifications
        │              ▲   ▲          │  ▲  │           │  ▲               │   ▲
        │              │   └─ HTTP ───┘  │  │           │  └─ HTTP ───────┼───┘ (reminder job)
        │              │                 └──┼── HTTP ───┘                 │
        └──────────────┴─────── RabbitMQ topic exchange "hcm.events" ─────┴──▶ MailHog (SMTP)
```

| Service | Language | Data store | Business job |
|---|---|---|---|
| **auth-service** | Node.js / Express | MongoDB | Accounts, login (JWT), roles, staff management |
| **patient-service** | Node.js / Express | MongoDB | Patient profiles, MRN, allergies, medical history |
| **appointment-service** | Node.js / Express | MySQL | Doctor directory, working hours, slot booking, visits |
| **billing-service** | Node.js / Express | MySQL | Invoices, line items, payments (mock card gateway) |
| **notification-service** | **Python** / FastAPI | MongoDB | In-app inbox, emails, scheduled reminders |
| **api-gateway** | Node.js / Express | — | Single entry point, routing, rate limiting |
| **frontend** | React (Vite) | — | Web portal for patients, doctors, reception, admin |

How this meets the brief:
- **More than four services**, each owning one business job and its own database.
- **Two storage technologies.** MongoDB is used for document-shaped data (users, medical files, notifications). MySQL is used for relational, transactional data (schedules with row locking, invoices and payments).
- **Direct service-to-service calls** over HTTP using the `x-internal-key` header. Paths under `/internal/*` are never exposed by the gateway.
  - appointment → patient: checks the patient exists and writes visit records into their history.
  - appointment → auth: syncs the doctor directory at startup.
  - billing → appointment: fetches the official appointment and fee before invoicing.
  - notification (Python) → appointment (Node): pulls upcoming visits for reminders.
- **Background work.** Services exchange domain events over RabbitMQ:
  - A booking sends confirmation emails without blocking the request.
  - A completed visit makes billing raise an invoice automatically.
  - A Python scheduler thread sends reminders 24 hours before each visit.
- **Two languages.** JavaScript is used for the MERN parts, and Python for the notification service.

### Events (`hcm.events` topic exchange)

| Routing key | Published by | Consumed by |
|---|---|---|
| `user.registered` | auth | patient (opens medical file), appointment (adds doctor), notification (welcome email) |
| `user.status_changed` | auth | appointment (activates or deactivates doctor) |
| `appointment.booked` | appointment | notification (patient confirmation + doctor alert) |
| `appointment.cancelled` / `appointment.no_show` | appointment | notification |
| `appointment.completed` | appointment | billing (raises invoice), notification |
| `invoice.created` / `invoice.paid` / `payment.failed` | billing | notification |

Consumers are idempotent: billing uses a unique `appointment_id`, notifications use a unique `dedupKey`, and patient records are unique per appointment. Redelivered messages are therefore safe.

## Running

Requires Docker and Docker Compose.

```bash
cp .env.example .env        # optional; sensible defaults are built in
docker compose up -d --build
```

| URL | What |
|---|---|
| http://localhost:3000 | Web app |
| http://localhost:8000/api/health | Gateway + health of every service |
| http://localhost:8025 | MailHog inbox (every email the system sends) |
| http://localhost:15672 | RabbitMQ console (`hcm` / `hcmpw`) |
| `localhost:3307` / `localhost:27018` | MySQL / MongoDB from your host |

### Demo accounts (seeded on first start)

| Role | Email | Password |
|---|---|---|
| Admin | admin@hcm.local | admin123 |
| Receptionist | reception@hcm.local | reception123 |
| Doctors | ayesha@ / imran@ / nadia@ / farhan@hcm.local | doctor123 |
| Patient | register at `/register` | — |

### End-to-end walkthrough
1. **Register a patient.** The patient-service opens a medical file and a welcome email arrives in MailHog.
2. **Book a doctor.** As the patient, go to *Find a Doctor* and pick a slot. A confirmation email is sent and the doctor gets an in-app alert.
3. **Complete the visit.** Sign in as that doctor, then open *My Schedule* and choose *Complete*. Enter a diagnosis and prescription.
   - The visit is written to the patient's medical records.
   - billing-service raises an invoice in the background.
4. **Pay the bill.** As the patient, go to *Billing* and pay with card `4242 4242 4242 4242`. A receipt email follows. Card numbers ending in `0000` are declined.
5. **Watch reminders.** Appointments within the next 24 hours get a reminder, sent by the Python scheduler every 60 seconds.

## Local development without Docker

Run MongoDB, MySQL (with `infra/mysql/init.sql`), RabbitMQ and MailHog yourself. Then for each service:

```bash
# Node services (example: appointment-service)
cd services/appointment-service && npm install
MYSQL_URI=mysql://appointment_svc:appointment_pw@localhost:3307/hcm_appointments \
RABBITMQ_URL=amqp://hcm:hcmpw@localhost:5672 JWT_SECRET=dev INTERNAL_API_KEY=dev \
AUTH_SERVICE_URL=http://localhost:4001 PATIENT_SERVICE_URL=http://localhost:4002 npm run dev

# Python notification-service
cd services/notification-service && pip install -r requirements.txt
uvicorn app.main:app --port 5000 --reload

# Frontend (proxies /api to localhost:8000)
cd frontend && npm install && npm run dev
```

The environment variables each service reads are listed in its `.env.example`. Copy it to `.env` and fill in real values.

## Health checks

Every service exposes the same two endpoints:

| Endpoint | Use | Behaviour |
|---|---|---|
| `GET /live` | Liveness probe | `200` while the process answers. No dependency checks. |
| `GET /health` | Readiness probe, monitoring | Checks the service's dependencies (MongoDB / MySQL, RabbitMQ), 2 s timeout each. `200 {"status":"ok"}` or `503 {"status":"degraded"}` with a `checks` map showing what is `down`. |

`GET /api/health` on the gateway combines every service's `/health` into one view. The frontend's nginx answers `GET /health` itself.

## Project layout

```
docker-compose.yml        all services + MongoDB, MySQL, RabbitMQ, MailHog
infra/mysql/init.sql      per-service MySQL databases and users
services/
  api-gateway/            Node — reverse proxy
  auth-service/           Node + MongoDB
  patient-service/        Node + MongoDB
  appointment-service/    Node + MySQL
  billing-service/        Node + MySQL
  notification-service/   Python (FastAPI, pika, pymongo)
frontend/                 React + Vite, served by nginx
```
