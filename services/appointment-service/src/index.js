const express = require('express');
const db = require('./db');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
const { log, requestContext } = require('./lib/logger');
const { httpMetrics, metricsHandler } = require('./lib/metrics');
const doctors = require('./doctors');

const PORT = process.env.PORT || 4003;

async function main() {
  await db.init();
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('appointment-service.users', ['user.registered', 'user.status_changed'], doctors.onUserEvent);

  const app = express();
  app.disable('x-powered-by');
  // Request id and access log first, then metrics. /metrics is scraped by Prometheus from inside
  // the cluster.
  app.use(requestContext);
  app.use(httpMetrics());
  app.use(express.json());
  app.get('/metrics', metricsHandler);

  app.use(
    healthRoutes('appointment-service', {
      mysql: () => db.pool.query('SELECT 1'),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
      // rollback drill #660905: DRILL_FAIL_HEALTH is set only in the PROD ConfigMap, so DEV passes and PROD rolls back.
      // (Not NODE_ENV: the Dockerfile sets NODE_ENV=production in every environment.)
      drill: () => { if (process.env.DRILL_FAIL_HEALTH === 'on') throw new Error('rollback drill #660905: bad release'); },
    })
  );
  app.use('/doctors', require('./routes/doctors'));
  app.use('/appointments', require('./routes/appointments').router);
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => log.info(`[appointments] listening on ${PORT}`));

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
  log.error('[appointments] failed to start', err);
  process.exit(1);
});
