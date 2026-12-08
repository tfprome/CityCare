const express = require('express');
const morgan = require('morgan');
const db = require('./db');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
const doctors = require('./doctors');

const PORT = process.env.PORT || 4003;

async function main() {
  await db.init();
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('appointment-service.users', ['user.registered', 'user.status_changed'], doctors.onUserEvent);

  const app = express();
  app.use(express.json());
  app.use(morgan('dev'));

  app.use(
    healthRoutes('appointment-service', {
      mysql: () => db.pool.query('SELECT 1'),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
    })
  );
  app.use('/doctors', require('./routes/doctors'));
  app.use('/appointments', require('./routes/appointments').router);
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => console.log(`[appointments] listening on ${PORT}`));

  // SIGTERM: stop taking requests, then close the broker and the database, in that order.
  onShutdown('appointments', [
    ['HTTP server', () => closeServer(server)],
    ['AMQP channel', events.close],
    ['MySQL pool', () => db.pool.end()],
  ]);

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
