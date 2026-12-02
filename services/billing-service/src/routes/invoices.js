const router = require('express').Router();
const crypto = require('crypto');
const { pool } = require('../db');
const events = require('../lib/events');
const { authenticate, authorize } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

const serialize = (i, items = [], payments = []) => ({
  id: i.id,
  invoiceNumber: i.invoice_number,
  appointmentId: i.appointment_id,
  patient: { userId: i.patient_user_id, name: i.patient_name, email: i.patient_email },
  doctorName: i.doctor_name,
  specialty: i.specialty,
  serviceDate: i.service_date,
  subtotal: i.subtotal,
  tax: i.tax,
  total: i.total,
  status: i.status,
  dueDate: i.due_date,
  paidAt: i.paid_at,
  createdAt: i.created_at,
  items: items.map((it) => ({ description: it.description, quantity: it.quantity, unitPrice: it.unit_price })),
  payments: payments.map((p) => ({ id: p.id, amount: p.amount, method: p.method, reference: p.reference, status: p.status, failureReason: p.failure_reason, createdAt: p.created_at })),
});

async function loadInvoice(id, user) {
  const [[inv]] = await pool.query('SELECT * FROM invoices WHERE id = ?', [id]);
  if (!inv) throw httpError(404, 'Invoice not found');
  if (user.role === 'patient' && inv.patient_user_id !== user.id) throw httpError(403, 'Not your invoice');
  return inv;
}

router.use(authenticate);

router.get(
  '/',
  authorize('patient', 'admin', 'receptionist'),
  asyncHandler(async (req, res) => {
    const where = [];
    const params = [];
    if (req.user.role === 'patient') {
      where.push('patient_user_id = ?');
      params.push(req.user.id);
    }
    if (req.query.status) {
      where.push('status = ?');
      params.push(req.query.status);
    }
    const [rows] = await pool.query(`SELECT * FROM invoices ${where.length ? 'WHERE ' + where.join(' AND ') : ''} ORDER BY created_at DESC LIMIT 300`, params);
    res.json(rows.map((r) => serialize(r)));
  })
);

router.get(
  '/summary',
  authorize('admin'),
  asyncHandler(async (req, res) => {
    const [[totals]] = await pool.query(
      `SELECT COALESCE(SUM(CASE WHEN status='paid' THEN total END),0) AS collected,
              COALESCE(SUM(CASE WHEN status='unpaid' THEN total END),0) AS outstanding,
              SUM(status='unpaid') AS unpaidCount, SUM(status='paid') AS paidCount,
              SUM(status='unpaid' AND due_date < CURDATE()) AS overdueCount
       FROM invoices`
    );
    const [byMethod] = await pool.query("SELECT method, COUNT(*) AS count, SUM(amount) AS amount FROM payments WHERE status='succeeded' GROUP BY method");
    res.json({
      collected: Number(totals.collected),
      outstanding: Number(totals.outstanding),
      paidCount: Number(totals.paidCount) || 0,
      unpaidCount: Number(totals.unpaidCount) || 0,
      overdueCount: Number(totals.overdueCount) || 0,
      byMethod,
    });
  })
);

router.get(
  '/:id',
  authorize('patient', 'admin', 'receptionist'),
  asyncHandler(async (req, res) => {
    const inv = await loadInvoice(req.params.id, req.user);
    const [items] = await pool.query('SELECT * FROM invoice_items WHERE invoice_id = ?', [inv.id]);
    const [payments] = await pool.query('SELECT * FROM payments WHERE invoice_id = ? ORDER BY created_at DESC', [inv.id]);
    res.json(serialize(inv, items, payments));
  })
);

// Mock payment gateway. Card numbers ending in 0000 are declined, so failures can be demonstrated.
function chargeCard(cardNumber, amount) {
  const digits = String(cardNumber || '').replace(/\D/g, '');
  if (digits.length < 12) return { ok: false, reason: 'Invalid card number' };
  if (digits.endsWith('0000')) return { ok: false, reason: 'Card declined by issuer' };
  return { ok: true, reference: `CH_${crypto.randomBytes(6).toString('hex').toUpperCase()}`, amount };
}

router.post(
  '/:id/pay',
  authorize('patient', 'admin', 'receptionist'),
  asyncHandler(async (req, res) => {
    const inv = await loadInvoice(req.params.id, req.user);
    if (inv.status !== 'unpaid') throw httpError(409, `Invoice is ${inv.status}`);
    const method = req.body?.method || 'card';
    if (!['card', 'cash', 'insurance', 'mobile'].includes(method)) throw httpError(400, 'Unknown payment method');
    if (req.user.role === 'patient' && !['card', 'mobile'].includes(method)) throw httpError(400, 'Online payments must be by card or mobile wallet');

    let outcome;
    if (method === 'card') outcome = chargeCard(req.body?.cardNumber, inv.total);
    else outcome = { ok: true, reference: `${method.toUpperCase()}_${crypto.randomBytes(5).toString('hex').toUpperCase()}` };

    const reference = outcome.reference || `FAIL_${crypto.randomBytes(4).toString('hex').toUpperCase()}`;
    const conn = await pool.getConnection();
    try {
      await conn.beginTransaction();
      // Lock the invoice so two simultaneous payments can't both succeed.
      const [[locked]] = await conn.query('SELECT status FROM invoices WHERE id = ? FOR UPDATE', [inv.id]);
      if (locked.status !== 'unpaid') throw httpError(409, `Invoice is ${locked.status}`);
      await conn.query(
        'INSERT INTO payments (invoice_id, amount, method, reference, status, failure_reason, received_by) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [inv.id, inv.total, method, reference, outcome.ok ? 'succeeded' : 'failed', outcome.ok ? null : outcome.reason, req.user.role]
      );
      if (outcome.ok) await conn.query("UPDATE invoices SET status = 'paid', paid_at = NOW() WHERE id = ?", [inv.id]);
      await conn.commit();
    } catch (err) {
      await conn.rollback();
      throw err;
    } finally {
      conn.release();
    }

    const payload = {
      invoiceId: inv.id,
      invoiceNumber: inv.invoice_number,
      patientUserId: inv.patient_user_id,
      patientName: inv.patient_name,
      patientEmail: inv.patient_email,
      amount: inv.total,
      method,
      reference,
    };
    if (!outcome.ok) {
      events.publish('payment.failed', { ...payload, reason: outcome.reason });
      throw httpError(402, outcome.reason);
    }
    events.publish('invoice.paid', payload); // -> notification-service emails the receipt
    const [[fresh]] = await pool.query('SELECT * FROM invoices WHERE id = ?', [inv.id]);
    res.json(serialize(fresh));
  })
);

router.patch(
  '/:id/void',
  authorize('admin'),
  asyncHandler(async (req, res) => {
    const inv = await loadInvoice(req.params.id, req.user);
    if (inv.status !== 'unpaid') throw httpError(409, 'Only unpaid invoices can be voided');
    await pool.query("UPDATE invoices SET status = 'void' WHERE id = ?", [inv.id]);
    const [[fresh]] = await pool.query('SELECT * FROM invoices WHERE id = ?', [inv.id]);
    res.json(serialize(fresh));
  })
);

module.exports = router;
