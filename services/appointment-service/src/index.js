const express = require('express');
const morgan = require('morgan');
const db = require('./db');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const doctors = require('./doctors');

const PORT = process.env.PORT || 4003;

async function main() {
  await db.init();
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('appointment-service.users', ['user.registered', 'user.status_changed'], doctors.onUserEvent);

  const app = express();
  app.use(express.json());
  app.use(morgan('dev'));

  app.get('/health', (req, res) => res.json({ service: 'appointment-service', status: 'ok' }));
  app.use('/doctors', require('./routes/doctors'));
  app.use('/appointments', require('./routes/appointments').router);
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  app.listen(PORT, () => console.log(`[appointments] listening on ${PORT}`));

  // Reconcile the doctor directory with auth-service (covers events missed before our queue existed,
  // or while this service was down). Runs at startup and then periodically.
  doctors.syncFromAuth();
  const resyncMs = Number(process.env.DOCTOR_SYNC_INTERVAL_SECONDS || 300) * 1000;
  setInterval(() => doctors.syncFromAuth(1), resyncMs).unref();
}

main().catch((err) => {
  console.error('[appointments] failed to start', err);
  process.exit(1);
});
