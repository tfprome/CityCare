# ARD-002 · Auth service

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
Every part of CityCare needs to know **who the user is** and **what they may do**. There are four roles: patient, doctor, receptionist and admin. Someone must:

- register accounts and check passwords safely,
- give the user proof of identity that other services can trust,
- let admins create staff, change roles and deactivate people,
- tell the rest of the system when a user is created or changes status.

**Why a separate service:** security code is the most sensitive in the system. Keeping it in one small service limits who can touch password hashes, keeps the login rules in one place, and lets us harden or release it alone. If login lived inside, say, the patient service, a bug there could expose every staff account.

## 3. Decision

| Layer | Choice |
|---|---|
| Language and runtime | Node.js 22 |
| Web framework | Express 4 |
| Database | **MongoDB**, database `hcm_auth`, through Mongoose 8 |
| Password hashing | `bcryptjs` (salted, slow by design) |
| Identity proof | **JWT** signed with HS256 (`jsonwebtoken`), valid for `JWT_EXPIRES_IN` (8 hours) |
| Events published | `user.registered`, `user.status_changed` on RabbitMQ (ARD-008) |
| Port | 4001 |

How it works:
1. At login, the service checks the bcrypt hash and returns a signed JWT containing the user ID (`sub`) and `role`.
2. **Every other service checks that token itself** with the shared `JWT_SECRET`, without calling auth-service. Each service has `src/lib/auth.js` for this.
3. When a user is created or deactivated, an event tells:
   - patient-service, which opens a medical file,
   - appointment-service, which adds or deactivates the doctor,
   - notification-service, which sends a welcome email.

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **Sessions stored on the server** | Every request to every service would need a session lookup, meaning a shared session store (Redis) or a call to auth. That adds a component and a dependency on every request. A JWT is checked locally in microseconds. |
| **Keycloak or another identity product** | Full-featured (OAuth, SSO), but it is a heavy Java service needing about 512 MB to 1 GB of memory and its own database. PROD has 4 GB in total. It's overkill for four roles and email-and-password login. |
| **AWS Cognito / Auth0** | Managed or third-party, so DEV (local VM) and PROD would work differently. The engagement terms also forbid third-party services. |
| **MySQL for users** | It would work, but user records vary by role. Only doctors carry a specialty, fee, working hours and slot length. In MySQL that means nullable columns or an extra table. In MongoDB the `doctorProfile` is simply embedded in the user document when it applies. |
| **Native `bcrypt` instead of `bcryptjs`** | Native bcrypt is faster, but it needs a C++ build step that complicates the slim Alpine images. `bcryptjs` is pure JavaScript and is fast enough at login volumes. |

## 5. Why this stack
- **MongoDB fits the data shape.** A user is one document. The optional, role-specific `doctorProfile` (specialty, fee, working hours, slot length) is embedded (`services/auth-service/src/models/User.js`), so there are no joins and no nullable columns.
- **Email uniqueness is enforced by the database**, through a unique index on `email`, so two accounts can never share an email even under concurrent sign-ups.
- **JWT keeps the other services independent.** They can authorise requests even if auth-service is briefly down, which is good for availability and for releasing one service at a time.
- **Node.js and Express** match four other services, so there is one toolchain and one image pattern.

## 6. Consequences
**Positive**
- Login and role rules live in one place, and other services stay simple.
- No per-request dependency on auth-service.
- Events keep the doctor directory, the patient files and the welcome emails in step automatically.

**Negative, and how it's handled**
- **Tokens can't be revoked instantly.** A deactivated user's token keeps working until it expires (up to 8 hours). Mitigations: a short expiry, and the `user.status_changed` event lets services react. A token deny-list would be the upgrade.
- **A shared `JWT_SECRET`** means any service holding it could create tokens. It is stored as a secret (Kubernetes Secret, or Parameter Store in PROD), never in code or images. Upgrade path: RS256, where auth signs with a private key and the others only hold the public key.
- **Demo accounts are seeded on first start** (`src/seed.js`) for demos. Their passwords must come from secrets, not code, before any real use.

## 7. Links
- ARD-003 Patient service, ARD-004 Appointment service and ARD-006 Notification service consume this service's events.
- ARD-008 Messaging.
- Handbook must-have 7 (secure, no secrets in code).
