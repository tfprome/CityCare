# ARD-003 · Patient service

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
A clinic keeps a **medical file** for every patient:
- **A medical record number (MRN).**
- **Personal details:** date of birth, gender and blood group.
- **Medical background:** allergies and chronic conditions.
- **An emergency contact.**
- **A growing history of visits,** each with a diagnosis, prescription and notes.

Doctors read the whole file before a visit, and appointment-service adds a new entry after each one.

**Why a separate service:** medical data is the most private data in the system and has its own rules: who may read it, how long it is kept, and how it is backed up. Keeping it apart from login (ARD-002) and scheduling (ARD-004) means:
- access can be controlled tightly,
- it can be backed up and restored on its own (must-have 6),
- a bug in booking or billing can't corrupt medical history.

## 3. Decision

| Layer | Choice |
|---|---|
| Language and runtime | Node.js 22 |
| Web framework | Express 4 |
| Database | **MongoDB**, database `hcm_patients`, through Mongoose 8 |
| Events consumed | `user.registered`, which opens a medical file for each new patient account |
| Internal API | `/internal/*` (shared-key protected) is used by appointment-service to check a patient exists and to add visit records |
| Port | 4002 |

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **MySQL with normalised tables** (patients, allergies, conditions, records, contacts) | Reading one file would need four or five joins, and every new medical field would need a schema migration. Clinics add fields often, so the schema would keep changing. |
| **Storing patient data inside auth-service** | Mixes login data with medical data. A breach or bug in one exposes the other, and they couldn't be backed up or released separately. |
| **A dedicated health-records standard (FHIR server)** | It's the right answer for a hospital network sharing data with other systems, but it is a large, heavy product and far beyond what this clinic needs. |

## 5. Why this stack
- **One patient = one document.** The whole file is read and written as one unit: the lists (`allergies`, `chronicConditions`), the embedded `emergencyContact` and the `records[]` visit history (`services/patient-service/src/models/Patient.js`). That's one query, with no joins.
- **A flexible schema.** New optional fields such as `bloodGroup` can be added without a migration. Old documents simply don't have them.
- **Built-in uniqueness:** `userId` and `mrn` have unique indexes, so one account can never get two files.
- **Safe event handling.** The file is created with an upsert on `userId` (`src/index.js`), so if RabbitMQ delivers the same `user.registered` twice, the second delivery changes nothing.
- **Node.js and Express** use the same toolchain and image pattern as the other Node services.

## 6. Consequences
**Positive**
- Fast, simple reads of the full medical file.
- Medical data is isolated from every other domain.
- A file is opened automatically when a patient registers, without the user having to wait.

**Negative, and how it's handled**
- **`records[]` grows forever inside one document.** That's fine at clinic scale: a document can hold thousands of visits before reaching MongoDB's 16 MB limit. If that ever matters, records move to their own collection.
- **There's a short delay after sign-up.** The file is created from an event a moment after registration. If appointment-service asks before it exists, it gets "patient not found" and the user retries. This also means a second consumer on the same queue (for example, a stray local copy) can steal the event (see ARD-008).
- **Personal and medical data live here.** It must be backed up and encrypted at rest, and personal details must be masked before any analytics export (Data Engineering guideline §5).

## 7. Links
- ARD-002 Auth service (event source), ARD-004 Appointment service (adds visit records), ARD-008 Messaging.
- Handbook must-haves 6 (backup and restore) and 7 (security). Data Engineering guideline §5 (privacy).
