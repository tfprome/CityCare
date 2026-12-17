const express = require('express');
const db = require('./db');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
const { log, requestContext } = require('./lib/logger');
const { httpMetrics, metricsHandler } = require('./lib/metrics');
const { onAppointmentCompleted } = require('./invoicing');

const PORT = process.env.PORT || 4004;

async function main() {
  await db.init();
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('billing-service.appointments', ['appointment.completed'], onAppointmentCompleted);

  const app = express();
  app.disable('x-powered-by');
  // Request id and access log first, then metrics. /metrics is scraped by Prometheus from inside
  // the cluster.
  app.use(requestContext);
  app.use(httpMetrics());
  app.use(express.json());
  app.get('/metrics', metricsHandler);

  app.use(
    healthRoutes('billing-service', {
      mysql: () => db.pool.query('SELECT 1'),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
    })
  );
  app.use('/invoices', require('./routes/invoices'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => log.info(`[billing] listening on ${PORT}`));

  // SIGTERM: stop taking requests, then close the broker and the database, in that order.
  onShutdown('billing', [
    ['HTTP server', () => closeServer(server)],
    ['AMQP channel', events.close],
    ['MySQL pool', () => db.pool.end()],
  ]);
}

main().catch((err) => {
  log.error('[billing] failed to start', err);
  process.exit(1);
});
