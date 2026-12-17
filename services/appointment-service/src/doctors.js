// Doctor directory kept in sync with auth-service (event-driven + startup reconciliation).
const { pool } = require('./db');
const { callService } = require('./lib/http');
const { log } = require('./lib/logger');

const toTime = (t, fallback) => {
  const v = t || fallback;
  return v.length === 5 ? `${v}:00` : v;
};

async function upsertDoctor(user) {
  const p = user.doctorProfile || {};
  await pool.query(
    `INSERT INTO doctors (user_id, name, email, specialty, fee, bio, work_start, work_end, slot_minutes, active)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON DUPLICATE KEY UPDATE name = VALUES(name), email = VALUES(email), active = VALUES(active)`,
    [
      user.userId || user.id,
      user.name,
      user.email,
      p.specialty || 'General Medicine',
      p.fee ?? 0,
      p.bio || null,
      toTime(p.workStart, '09:00'),
      toTime(p.workEnd, '17:00'),
      p.slotMinutes || 30,
      user.active === false ? 0 : 1,
    ]
  );
}

async function syncFromAuth(retries = 30) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      const doctors = await callService(`${process.env.AUTH_SERVICE_URL}/internal/users?role=doctor`);
      for (const d of doctors) await upsertDoctor(d);
      log.info(`[doctors] synced ${doctors.length} doctors from auth-service`);
      return;
    } catch (err) {
      log.warn(`[doctors] auth-service not ready (${attempt}/${retries}): ${err.message}`);
      await new Promise((r) => setTimeout(r, 2000));
    }
  }
  log.error('[doctors] giving up initial sync; will rely on events');
}

async function onUserEvent(data, key) {
  if (key === 'user.registered' && data.role === 'doctor') {
    await upsertDoctor(data);
    log.info(`[doctors] added ${data.name}`);
  }
  if (key === 'user.status_changed' && data.role === 'doctor') {
    await pool.query('UPDATE doctors SET active = ? WHERE user_id = ?', [data.active ? 1 : 0, data.userId]);
  }
}

module.exports = { syncFromAuth, onUserEvent };
