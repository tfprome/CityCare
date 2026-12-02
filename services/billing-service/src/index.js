const express = require('express');
const morgan = require('morgan');
const db = require('./db');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { onAppointmentCompleted } = require('./invoicing');

const PORT = process.env.PORT || 4004;

async function main() {
  await db.init();
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('billing-service.appointments', ['appointment.completed'], onAppointmentCompleted);

  const app = express();
  app.use(express.json());
  app.use(morgan('dev'));

  app.get('/health', (req, res) => res.json({ service: 'billing-service', status: 'ok' }));
  app.use('/invoices', require('./routes/invoices'));
  app.use(errorHandler);

  app.listen(PORT, () => console.log(`[billing] listening on ${PORT}`));
}

main().catch((err) => {
  console.error('[billing] failed to start', err);
  process.exit(1);
});
