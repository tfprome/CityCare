const router = require('express').Router();
const { pool } = require('../db');
const { authenticate, authorize } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');
const t = require('../time');

const serialize = (d) => ({
  id: d.id,
  userId: d.user_id,
  name: d.name,
  email: d.email,
  specialty: d.specialty,
  fee: d.fee,
  bio: d.bio,
  workStart: d.work_start.slice(0, 5),
  workEnd: d.work_end.slice(0, 5),
  slotMinutes: d.slot_minutes,
  active: Boolean(d.active),
});

router.use(authenticate);

router.get(
  '/',
  asyncHandler(async (req, res) => {
    const where = [];
    if (process.env.ROLLBACK_DRILL !== 'off') throw new Error('rollback drill #660905: broken route');
    const params = [];
    if (!(req.user.role === 'admin' && req.query.all)) where.push('active = 1');
    if (req.query.specialty) {
      where.push('specialty = ?');
      params.push(req.query.specialty);
    }
    if (req.query.q) {
      where.push('(name LIKE ? OR specialty LIKE ?)');
      params.push(`%${req.query.q}%`, `%${req.query.q}%`);
    }
    const [rows] = await pool.query(
      `SELECT * FROM doctors ${where.length ? 'WHERE ' + where.join(' AND ') : ''} ORDER BY specialty, name`,
      params
    );
    res.json(rows.map(serialize));
  })
);

router.get(
  '/specialties',
  asyncHandler(async (req, res) => {
    const [rows] = await pool.query('SELECT specialty, COUNT(*) AS doctors FROM doctors WHERE active = 1 GROUP BY specialty ORDER BY specialty');
    res.json(rows);
  })
);

router.get(
  '/me',
  authorize('doctor'),
  asyncHandler(async (req, res) => {
    const [[doc]] = await pool.query('SELECT * FROM doctors WHERE user_id = ?', [req.user.id]);
    if (!doc) throw httpError(404, 'Doctor profile not found');
    res.json(serialize(doc));
  })
);

router.get(
  '/:id',
  asyncHandler(async (req, res) => {
    const [[doc]] = await pool.query('SELECT * FROM doctors WHERE id = ?', [req.params.id]);
    if (!doc) throw httpError(404, 'Doctor not found');
    res.json(serialize(doc));
  })
);

// Free/busy slots for a given day.
router.get(
  '/:id/slots',
  asyncHandler(async (req, res) => {
    const date = req.query.date;
    if (!t.isValidDate(date)) throw httpError(400, 'date must be YYYY-MM-DD');
    const [[doc]] = await pool.query('SELECT * FROM doctors WHERE id = ? AND active = 1', [req.params.id]);
    if (!doc) throw httpError(404, 'Doctor not found');

    const [booked] = await pool.query(
      `SELECT start_time FROM appointments WHERE doctor_id = ? AND appointment_date = ? AND status = 'booked'`,
      [doc.id, date]
    );
    const taken = new Set(booked.map((b) => b.start_time));
    const today = t.localDate();
    const now = t.nowMinutes();

    const slots = t.daySlots(doc).map((start) => {
      const past = date < today || (date === today && t.toMinutes(start) <= now);
      return { time: start.slice(0, 5), available: !past && !taken.has(start), reason: past ? 'past' : taken.has(start) ? 'booked' : null };
    });
    res.json({ doctorId: doc.id, date, slotMinutes: doc.slot_minutes, slots });
  })
);

// Admin (or the doctor themself) can adjust fee and working hours.
router.put(
  '/:id',
  authorize('admin', 'doctor'),
  asyncHandler(async (req, res) => {
    const [[doc]] = await pool.query('SELECT * FROM doctors WHERE id = ?', [req.params.id]);
    if (!doc) throw httpError(404, 'Doctor not found');
    if (req.user.role === 'doctor' && doc.user_id !== req.user.id) throw httpError(403, 'You can only edit your own schedule');

    const { specialty, fee, bio, workStart, workEnd, slotMinutes } = req.body || {};
    const next = {
      specialty: specialty ?? doc.specialty,
      fee: fee ?? doc.fee,
      bio: bio ?? doc.bio,
      work_start: workStart ? t.normaliseTime(workStart) : doc.work_start,
      work_end: workEnd ? t.normaliseTime(workEnd) : doc.work_end,
      slot_minutes: slotMinutes ? Number(slotMinutes) : doc.slot_minutes,
    };
    if (Number(next.fee) < 0) throw httpError(400, 'Fee cannot be negative');
    if (![10, 15, 20, 30, 45, 60].includes(next.slot_minutes)) throw httpError(400, 'Slot length must be 10, 15, 20, 30, 45 or 60 minutes');
    if (!t.isValidTime(next.work_start) || !t.isValidTime(next.work_end) || t.toMinutes(next.work_start) >= t.toMinutes(next.work_end)) {
      throw httpError(400, 'Working hours are invalid');
    }

    await pool.query(
      'UPDATE doctors SET specialty = ?, fee = ?, bio = ?, work_start = ?, work_end = ?, slot_minutes = ? WHERE id = ?',
      [next.specialty, next.fee, next.bio, next.work_start, next.work_end, next.slot_minutes, doc.id]
    );
    const [[updated]] = await pool.query('SELECT * FROM doctors WHERE id = ?', [doc.id]);
    res.json(serialize(updated));
  })
);

module.exports = router;
