# ARD-008 · Messaging between services (RabbitMQ)

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
Many actions in CityCare cause follow-up work in *other* services:

| When this happens… | …these must follow |
|---|---|
| A user registers | A medical file is opened. A doctor is added to the directory. A welcome email is sent. |
| An appointment is booked or cancelled | The patient and the doctor are notified. |
| A visit is completed | An invoice is raised. The patient is notified. |
| An invoice is paid, or a payment fails | A receipt or a warning is sent. |

If the service doing the action called every follow-up service directly and waited:
- the user would wait for all of them,
- **one broken service would break the action itself.** For example, a mail outage would stop bookings.

The brief also requires that **at least one job happens in the background**.

## 3. Decision
Services publish **events** to **one RabbitMQ topic exchange, `hcm.events`**, and carry on immediately. Each interested service has **its own durable queue** bound to the event names it cares about.

| Setting | Choice | Why |
|---|---|---|
| Broker | RabbitMQ 3.13 | See section 4 |
| Exchange | One **topic** exchange, `hcm.events` | Event names like `appointment.completed` route by name, and new consumers can subscribe without changing publishers |
| Queues | One durable queue per consuming service (for example `billing-service.appointments`) | Each service gets its own copy of each event, and messages survive a broker restart |
| Messages | Persistent JSON: `{ event, occurredAt, data }` | Readable, and survives restarts |
| Delivery | Manual acknowledgement, prefetch 10 | A message is removed only after it has been handled successfully |
| Failures | Retry once, then drop and log | Stops one bad message from blocking the queue forever |
| Libraries | `amqplib` (Node.js), `pika` (Python) | The standard client for each language |

Events in use:

| Event | Published by | Consumed by |
|---|---|---|
| `user.registered` | auth | patient, appointment, notification |
| `user.status_changed` | auth | appointment |
| `appointment.booked` / `.cancelled` / `.no_show` | appointment | notification |
| `appointment.completed` | appointment | billing, notification |
| `invoice.created` / `invoice.paid` / `payment.failed` | billing | notification |

Direct HTTP calls are still used where an **answer is needed right away**. Examples: "does this patient exist?" before booking, or "what is the official fee?" before invoicing.

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **Only direct HTTP calls** | Slow responses, and a chain of failures: if notification-service is down, bookings fail. |
| **Apache Kafka** | Built for very high volumes and replaying history, but it is heavy, about 1 GB of memory or more. PROD has 4 GB for everything. That's overkill for a clinic's event volume. |
| **Redis pub/sub** | Light, but messages are lost if a consumer is offline, so there are no durable queues. A missed `appointment.completed` would mean a missing invoice. |
| **AWS SQS / SNS** | Managed and cheap, but DEV runs on a local VM. The code and behaviour would differ between DEV and PROD, and DEV would depend on AWS. |
| **NATS** | Light and fast, but its durable mode (JetStream) is newer and less familiar. RabbitMQ is the more common, well-documented choice for "work queue per service". |

## 5. Why this stack
- **Durable, acknowledged delivery.** A message stays in the queue until a consumer confirms it, so stopping or restarting a service loses no work. This matters for the failure tests in must-have 6.
- **Fits the memory budget.** A single RabbitMQ node runs comfortably in about 150–250 MB.
- **Same broker in every environment:** Docker Compose, the DEV VM and PROD all run the same image and settings.
- **Built-in management UI** (port 15672) shows queues, consumers and message rates, which is useful for debugging and the live demo.
- **The consumers tolerate repeats.** Every consumer is written so that receiving the same event twice changes nothing:
  - billing: `UNIQUE appointment_id`
  - notification: `dedupKey`
  - patient: upsert on `userId`

  That makes the "retry once" policy safe.

## 6. Consequences
**Positive**
- Actions respond fast and keep working when a downstream service is down. Queued events are processed when it comes back.
- New features can listen to existing events without changing the publisher.
- Provides the background work the brief requires.

**Negative, and how it's handled**
- **Updates arrive a moment later, not instantly.** For example, a medical file appears shortly after sign-up rather than at the same instant. The UI and consumers handle "not there yet".
- **One more stateful component** to run, monitor and back up. In Kubernetes it will run as a StatefulSet with a persistent volume, with health checks, and it will be included in alerts.
- **Two consumers on one queue split its messages.** RabbitMQ treats them as workers sharing the load and gives each message to only one of them.
  - **This happened on 2 Dec 2026:** a local `npm run dev` copy and the Docker copy shared one broker, so half the `user.registered` events went to the wrong copy. Patients went missing and doctors were duplicated.
  - **Rule:** each environment gets its own broker or vhost, and the broker is never reachable from outside the cluster.
- **Dropped messages after one retry.** A message that fails twice is logged and dropped. The upgrade is a **dead-letter queue**, so failed messages can be inspected and replayed.
- **Services exit when the RabbitMQ connection drops** (`src/lib/events.js`), and Kubernetes restarts them with a fresh connection. That is simple and reliable, but it causes a short restart during a broker outage.

## 7. Links
- ARD-002 to ARD-006: the publishers and consumers listed above.
- Handbook §3.1 (background job) and must-haves 5 (alerts) and 6 (failure tests).
