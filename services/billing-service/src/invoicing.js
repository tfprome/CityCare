// Background job: turn completed appointments into invoices.
const { pool } = require('./db');
const events = require('./lib/events');
const { callService } = require('./lib/http');

const TAX_RATE = Number(process.env.TAX_RATE ?? 0.05);
const REGISTRATION_FEE = Number(process.env.SERVICE_CHARGE ?? 100);
const round = (n) => Math.round(n * 100) / 100;

async function onAppointmentCompleted(data) {
  // Direct call: fetch the authoritative appointment (fee, patient) instead of trusting the event blindly.
  const appt = await callService(`${process.env.APPOINTMENT_SERVICE_URL}/internal/appointments/${data.appointmentId}`);
  if (appt.status !== 'completed') return;

  const [[exists]] = await pool.query('SELECT id FROM invoices WHERE appointment_id = ?', [appt.appointmentId]);
  if (exists) return; // idempotent on redelivery

  const items = [
    { description: `${appt.specialty} consultation - ${appt.doctorName}`, quantity: 1, unitPrice: Number(appt.fee) },
    { description: 'Clinic service charge', quantity: 1, unitPrice: REGISTRATION_FEE },
  ];
  const subtotal = round(items.reduce((s, i) => s + i.quantity * i.unitPrice, 0));
  const tax = round(subtotal * TAX_RATE);
  const total = round(subtotal + tax);
  const invoiceNumber = `INV-${new Date().getFullYear()}-${String(appt.appointmentId).padStart(6, '0')}`;

  const conn = await pool.getConnection();
  let invoiceId;
  try {
    await conn.beginTransaction();
    const [res] = await conn.query(
      `INSERT INTO invoices (invoice_number, appointment_id, patient_user_id, patient_name, patient_email, doctor_name, specialty,
                             service_date, subtotal, tax, total, due_date)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, DATE_ADD(CURDATE(), INTERVAL 14 DAY))`,
      [invoiceNumber, appt.appointmentId, appt.patientUserId, appt.patientName, appt.patientEmail, appt.doctorName, appt.specialty, appt.date, subtotal, tax, total]
    );
    invoiceId = res.insertId;
    for (const i of items) {
      await conn.query('INSERT INTO invoice_items (invoice_id, description, quantity, unit_price) VALUES (?, ?, ?, ?)', [invoiceId, i.description, i.quantity, i.unitPrice]);
    }
    await conn.commit();
  } catch (err) {
    await conn.rollback();
    if (err.code === 'ER_DUP_ENTRY') return;
    throw err;
  } finally {
    conn.release();
  }

  console.log(`[billing] invoice ${invoiceNumber} raised for appointment ${appt.appointmentId}`);
  events.publish('invoice.created', {
    invoiceId,
    invoiceNumber,
    appointmentId: appt.appointmentId,
    patientUserId: appt.patientUserId,
    patientName: appt.patientName,
    patientEmail: appt.patientEmail,
    doctorName: appt.doctorName,
    total,
  });
}

module.exports = { onAppointmentCompleted };
