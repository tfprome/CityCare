// Invoice money math, kept apart from the database so it can be unit-tested.
// Amounts are rounded to 2 decimals at each step, the same way they are stored (DECIMAL(10,2)).
const round = (n) => Math.round(n * 100) / 100;

// items: [{ quantity, unitPrice }] -> { subtotal, tax, total }
function computeTotals(items, taxRate) {
  const subtotal = round(items.reduce((s, i) => s + i.quantity * i.unitPrice, 0));
  const tax = round(subtotal * taxRate);
  const total = round(subtotal + tax);
  return { subtotal, tax, total };
}

// INV-<year>-<appointment id, 6 digits>: one invoice per appointment.
const invoiceNumber = (appointmentId, year = new Date().getFullYear()) =>
  `INV-${year}-${String(appointmentId).padStart(6, '0')}`;

module.exports = { round, computeTotals, invoiceNumber };
