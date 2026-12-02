# ARD-005 · Billing service

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
After every completed visit the clinic must:
- **Raise an invoice:** the consultation fee plus a service charge and tax.
- **Take payment:** online by card, or at the desk by cash, insurance or mobile payment.
- **Keep a record of every attempt,** including declined ones.

Money has rules that nothing else in the system has:
- amounts must be exact,
- an invoice must never be raised twice for one visit,
- it must never be paid twice.

**Why a separate service:** financial data needs its own audit trail, its own access rules and the strongest consistency. Keeping it apart means a scheduling bug can't change an amount, and billing can be released, backed up and reported on by itself. It's also the main source for the daily business report: revenue, paid versus unpaid (must-have 8).

## 3. Decision

| Layer | Choice |
|---|---|
| Language and runtime | Node.js 22 |
| Web framework | Express 4 |
| Database | **MySQL 8.4**, database `hcm_billing`, through `mysql2` |
| Money type | `DECIMAL(10,2)`, which is exact. Floating point is never used for money. |
| Duplicate protection | `UNIQUE` on `appointment_id` (one invoice per visit) and on `invoice_number` |
| Payment safety | A transaction with `SELECT … FOR UPDATE` on the invoice row before recording a payment |
| Events consumed | `appointment.completed`, which raises the invoice automatically |
| Events published | `invoice.created`, `invoice.paid`, `payment.failed` |
| Calls out (HTTP, internal key) | appointment-service, to fetch the official appointment and fee |
| Payment gateway | **A mock gateway** for the demo: cards ending in `0000` are declined. No real card data is processed. |
| Port | 4004 |

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **MongoDB** | Money needs exact decimals, strict uniqueness and multi-row transactions (an invoice, its items and its payments) as the normal case. A relational database is the standard and simplest tool for that. |
| **Taking the fee from the event message** | Messages could be replayed or tampered with. Billing instead fetches the official fee from appointment-service, the owner of that data, before invoicing. |
| **Billing inside appointment-service** | Money and scheduling would share one database and one release cycle. A booking bug could change amounts, and finance reports would load the booking database. |
| **A real payment provider** (Stripe, SSLCommerz) | The engagement forbids third-party services and paid accounts, and real card handling brings PCI obligations. The mock keeps the same flow (succeeded or failed payments, with a reason) so the platform can be demonstrated end to end. |

## 5. Why this stack
- **Exact and auditable.** `DECIMAL(10,2)` amounts. A separate `payments` table records every attempt with its status and failure reason. `invoice_items` explains each total (`services/billing-service/src/db.js`).
- **Safe to receive the same event twice.**
  - If RabbitMQ delivers `appointment.completed` again, the `UNIQUE (appointment_id)` constraint stops a second invoice.
  - Invoice creation runs in a transaction (`src/invoicing.js`), so an invoice never exists without its items.
- **No double payment.** Paying locks the invoice row (`SELECT status … FOR UPDATE`, `src/routes/invoices.js:114`) and checks it is still unpaid before recording the payment. Two clicks on "Pay" give one payment.
- **Same engine as appointment-service.** That means one relational technology to run, monitor, back up and restore, and fewer tools on the 4 GB server.
- **Node.js and Express** keep one toolchain across the Node services.

## 6. Consequences
**Positive**
- Invoices appear automatically after every visit, with no staff action.
- No duplicate invoices or payments, even with retries and double clicks.
- Clean, typed data that is ready for the daily revenue report.

**Negative, and how it's handled**
- **No `updated_at` on `invoices`.** When an invoice changes from unpaid to paid, a daily export that picks records by `updated_at` would miss the change. **Follow-up:** add `updated_at … ON UPDATE CURRENT_TIMESTAMP` before building the data flow (must-have 8).
- **Patient name and email are stored on the invoice** for receipts. That is personal data, which must be masked before the analytics export.
- **Billing waits for appointment-service** when invoicing. If it is down, invoice creation fails, and the event is retried once by RabbitMQ.
- **Only a mock gateway exists.** Real payments would need a provider integration and a compliance review, which are out of scope for this engagement.

## 7. Links
- ARD-004 Appointment service (event source, official fee), ARD-006 Notification (receipts), ARD-008 Messaging.
- Handbook must-haves 6 (backup and restore) and 8 (daily business report). Data Engineering guideline §1 and §5.
