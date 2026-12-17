const router = require('express').Router();
const { pool } = require('../db');
const events = require('../lib/events');
const { authenticate, authorize } = require('../lib/auth');
const { asyncHandler, httpError, callService } = require('../lib/http');
const { log } = require('../lib/logger');
const t = require('../time');

const SELECT = `
  SELECT a.*, d.name AS doctor_name, d.specialty, d.fee, d.user_id AS doctor_user_id, d.email AS doctor_email
  FROM appointments a JOIN doctors d ON d.id = a.doctor_id`;

const serialize = (a) => ({
  id: a.id,
  status: a.status,
  date: a.appointment_date,
  startTime: a.start_time.slice(0, 5),
  endTime: a.end_time.slice(0, 5),
  reason: a.reason,
  patient: { userId: a.patient_user_id, name: a.patient_name, email: a.patient_email, mrn: a.patient_mrn },
  doctor: { id: a.doctor_id, userId: a.doctor_user_id, name: a.doctor_name, specialty: a.specialty, fee: a.fee, email: a.doctor_email },
  diagnosis: a.diagnosis,
  prescription: a.prescription,
  notes: a.notes,
  cancelReason: a.cancel_reason,
  cancelledBy: a.cancelled_by,
  createdAt: a.created_at,
  updatedAt: a.updated_at,
});

// Shape shared by every appointment.* event.
const eventPayload = (a) => {
  const s = serialize(a);
  return {
    appointmentId: s.id,
    status: s.status,
    date: s.date,
    startTime: s.startTime,
    endTime: s.endTime,
    reason: s.reason,
    patientUserId: s.patient.userId,
    patientName: s.patient.name,
    patientEmail: s.patient.email,
    doctorUserId: s.doctor.userId,
    doctorName: s.doctor.name,
    doctorEmail: s.doctor.email,
    specialty: s.doctor.specialty,
    fee: s.doctor.fee,
    cancelReason: s.cancelReason,
    cancelledBy: s.cancelledBy,
  };
};

async function loadAppointment(id) {
  const [[row]] = await pool.query(`${SELECT} WHERE a.id = ?`, [id]);
  if (!row) throw httpError(404, 'Appointment not found');
  return row;
}

function assertCanView(user, a) {
  if (user.role === 'patient' && a.patient_user_id !== user.id) throw httpError(403, 'Not your appointment');
  if (user.role === 'doctor' && a.doctor_user_id !== user.id) throw httpError(403, 'Not your patient');
}

router.use(authenticate);

// Role-scoped listing with filters.
router.get(
  '/',
  asyncHandler(async (req, res) => {
    const where = [];
    const params = [];
    if (req.user.role === 'patient') {
      where.push('a.patient_user_id = ?');
      params.push(req.user.id);
    } else if (req.user.role === 'doctor') {
      where.push('d.user_id = ?');
      params.push(req.user.id);
    } else if (req.query.patientUserId) {
      where.push('a.patient_user_id = ?');
      params.push(req.query.patientUserId);
    }
    if (req.query.status) {
      where.push('a.status = ?');
      params.push(req.query.status);
    }
    if (req.query.date) {
      where.push('a.appointment_date = ?');
      params.push(req.query.date);
    }
    if (req.query.scope === 'upcoming') {
      where.push("a.status = 'booked' AND TIMESTAMP(a.appointment_date, a.start_time) >= ?");
      params.push(t.localDateTime());
    }
    const order = req.query.scope === 'upcoming' ? 'ASC' : 'DESC';
    const [rows] = await pool.query(
      `${SELECT} ${where.length ? 'WHERE ' + where.join(' AND ') : ''}
       ORDER BY a.appointment_date ${order}, a.start_time ${order} LIMIT 300`,
      params
    );
    res.json(rows.map(serialize));
  })
);

router.get(
  '/stats',
  authorize('admin', 'receptionist'),
  asyncHandler(async (req, res) => {
    const today = t.localDate();
    const [byStatus] = await pool.query('SELECT status, COUNT(*) AS count FROM appointments GROUP BY status');
    const [[todayRow]] = await pool.query(
      "SELECT COUNT(*) AS total, SUM(status = 'booked') AS pending, SUM(status = 'completed') AS completed FROM appointments WHERE appointment_date = ?",
      [today]
    );
    const [bySpecialty] = await pool.query(
      `SELECT d.specialty, COUNT(*) AS count FROM appointments a JOIN doctors d ON d.id = a.doctor_id
       WHERE a.status <> 'cancelled' GROUP BY d.specialty ORDER BY count DESC`
    );
    const [last7] = await pool.query(
      `SELECT appointment_date AS date, COUNT(*) AS count FROM appointments
       WHERE appointment_date BETWEEN DATE_SUB(?, INTERVAL 6 DAY) AND ? GROUP BY appointment_date ORDER BY appointment_date`,
      [today, today]
    );
    const [[doctors]] = await pool.query('SELECT COUNT(*) AS count FROM doctors WHERE active = 1');
    res.json({
      byStatus: Object.fromEntries(byStatus.map((r) => [r.status, r.count])),
      today: { total: todayRow.total || 0, pending: Number(todayRow.pending) || 0, completed: Number(todayRow.completed) || 0 },
      bySpecialty,
      last7Days: last7,
      activeDoctors: doctors.count,
    });
  })
);

router.get(
  '/:id',
  asyncHandler(async (req, res) => {
    const a = await loadAppointment(req.params.id);
    assertCanView(req.user, a);
    res.json(serialize(a));
  })
);

// Book an appointment. Patients book for themselves; front desk books on a patient's behalf.
router.post(
  '/',
  authorize('patient', 'receptionist', 'admin'),
  asyncHandler(async (req, res) => {
    const { doctorId, date, reason } = req.body || {};
    const startTime = t.normaliseTime(req.body?.startTime || '');
    const patientUserId = req.user.role === 'patient' ? req.user.id : req.body?.patientUserId;

    if (!doctorId || !t.isValidDate(date) || !t.isValidTime(startTime)) throw httpError(400, 'doctorId, date (YYYY-MM-DD) and startTime (HH:MM) are required');
    if (!patientUserId) throw httpError(400, 'patientUserId is required');
    const today = t.localDate();
    if (date < today || (date === today && t.toMinutes(startTime) <= t.nowMinutes())) throw httpError(400, 'Cannot book a time in the past');

    // Direct call: confirm the patient exists and pull their details from patient-service.
    let patient;
    try {
      patient = await callService(`${process.env.PATIENT_SERVICE_URL}/internal/patients/by-user/${encodeURIComponent(patientUserId)}`);
    } catch (err) {
      if (err.status === 404) throw httpError(409, 'Patient profile not found. If you just registered, try again in a moment.');
      throw httpError(502, 'Patient service unavailable');
    }

    const conn = await pool.getConnection();
    let id;
    try {
      await conn.beginTransaction();
      // Row lock on the doctor serialises concurrent bookings for the same doctor.
      const [[doc]] = await conn.query('SELECT * FROM doctors WHERE id = ? AND active = 1 FOR UPDATE', [doctorId]);
      if (!doc) throw httpError(404, 'Doctor not found or inactive');
      if (!t.daySlots(doc).includes(startTime)) throw httpError(400, "That time is not one of the doctor's slots");

      const [[clash]] = await conn.query(
        "SELECT id FROM appointments WHERE doctor_id = ? AND appointment_date = ? AND start_time = ? AND status = 'booked'",
        [doc.id, date, startTime]
      );
      if (clash) throw httpError(409, 'That slot has just been taken. Please pick another.');

      const [[own]] = await conn.query(
        "SELECT id FROM appointments WHERE patient_user_id = ? AND appointment_date = ? AND start_time = ? AND status = 'booked'",
        [patientUserId, date, startTime]
      );
      if (own) throw httpError(409, 'Patient already has an appointment at that time');

      const endTime = t.fromMinutes(t.toMinutes(startTime) + doc.slot_minutes);
      const [result] = await conn.query(
        `INSERT INTO appointments (doctor_id, patient_user_id, patient_name, patient_email, patient_mrn, appointment_date, start_time, end_time, reason)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [doc.id, patientUserId, patient.name, patient.email, patient.mrn, date, startTime, endTime, reason || null]
      );
      id = result.insertId;
      await conn.commit();
    } catch (err) {
      await conn.rollback();
      throw err;
    } finally {
      conn.release();
    }

    const a = await loadAppointment(id);
    events.publish('appointment.booked', eventPayload(a)); // -> notification-service (background confirmation)
    res.status(201).json(serialize(a));
  })
);

router.patch(
  '/:id/cancel',
  asyncHandler(async (req, res) => {
    const a = await loadAppointment(req.params.id);
    assertCanView(req.user, a);
    if (a.status !== 'booked') throw httpError(409, `Appointment is already ${a.status}`);
    await pool.query("UPDATE appointments SET status = 'cancelled', cancel_reason = ?, cancelled_by = ? WHERE id = ?", [
      req.body?.reason || null,
      req.user.role,
      a.id,
    ]);
    const updated = await loadAppointment(a.id);
    events.publish('appointment.cancelled', eventPayload(updated));
    res.json(serialize(updated));
  })
);

// Doctor closes the visit: clinical notes go to patient-service, billing is triggered by the event.
router.patch(
  '/:id/complete',
  authorize('doctor'),
  asyncHandler(async (req, res) => {
    const a = await loadAppointment(req.params.id);
    assertCanView(req.user, a);
    if (a.status !== 'booked') throw httpError(409, `Appointment is already ${a.status}`);
    const { diagnosis, prescription, notes } = req.body || {};
    if (!diagnosis) throw httpError(400, 'Diagnosis is required to complete a visit');

    // Direct call: write the visit into the patient's medical history (idempotent per appointment).
    try {
      await callService(`${process.env.PATIENT_SERVICE_URL}/internal/patients/by-user/${encodeURIComponent(a.patient_user_id)}/records`, {
        method: 'POST',
        body: {
          appointmentId: a.id,
          date: `${a.appointment_date}T${a.start_time}`,
          doctorUserId: a.doctor_user_id,
          doctorName: a.doctor_name,
          specialty: a.specialty,
          diagnosis,
          prescription,
          notes,
        },
      });
    } catch (err) {
      log.error(`[appointments] saving the medical record failed: ${err.message}`, { appointment_id: a.id });
      throw httpError(502, 'Could not save the medical record. Please try again.');
    }

    await pool.query("UPDATE appointments SET status = 'completed', diagnosis = ?, prescription = ?, notes = ? WHERE id = ?", [
      diagnosis,
      prescription || null,
      notes || null,
      a.id,
    ]);
    const updated = await loadAppointment(a.id);
    events.publish('appointment.completed', eventPayload(updated)); // -> billing-service raises the invoice
    res.json(serialize(updated));
  })
);

router.patch(
  '/:id/no-show',
  authorize('doctor', 'receptionist', 'admin'),
  asyncHandler(async (req, res) => {
    const a = await loadAppointment(req.params.id);
    assertCanView(req.user, a);
    if (a.status !== 'booked') throw httpError(409, `Appointment is already ${a.status}`);
    await pool.query("UPDATE appointments SET status = 'no_show' WHERE id = ?", [a.id]);
    const updated = await loadAppointment(a.id);
    events.publish('appointment.no_show', eventPayload(updated));
    res.json(serialize(updated));
  })
);

module.exports = { router, serialize, eventPayload, SELECT };
