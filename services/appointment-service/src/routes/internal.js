// Used by billing-service (appointment lookup) and notification-service (reminder job).
const router = require('express').Router();
const { pool } = require('../db');
const { internalOnly } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');
const { eventPayload, SELECT } = require('./appointments');
const t = require('../time');

router.use(internalOnly);

router.get(
  '/appointments/upcoming',
  asyncHandler(async (req, res) => {
    const hours = Math.min(Number(req.query.hours) || 24, 168);
    const now = new Date();
    const until = new Date(now.getTime() + hours * 3600 * 1000);
    const [rows] = await pool.query(
      `${SELECT} WHERE a.status = 'booked' AND TIMESTAMP(a.appointment_date, a.start_time) BETWEEN ? AND ?
       ORDER BY a.appointment_date, a.start_time`,
      [t.localDateTime(now), t.localDateTime(until)]
    );
    res.json(rows.map(eventPayload));
  })
);

router.get(
  '/appointments/:id',
  asyncHandler(async (req, res) => {
    const [[row]] = await pool.query(`${SELECT} WHERE a.id = ?`, [req.params.id]);
    if (!row) throw httpError(404, 'Appointment not found');
    res.json(eventPayload(row));
  })
);

module.exports = router;
