const express = require('express');
const mongoose = require('mongoose');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
const { log, requestContext } = require('./lib/logger');
const { httpMetrics, metricsHandler } = require('./lib/metrics');
const seed = require('./seed');

const PORT = process.env.PORT || 4001;

async function main() {
  await mongoose.connect(process.env.MONGO_URI);
  log.info('[auth] connected to MongoDB');
  await events.connect(process.env.RABBITMQ_URL);
  await seed();

  const app = express();
  app.disable('x-powered-by');
  // Request id and access log first, then metrics. /metrics is scraped by Prometheus from inside
  // the cluster.
  app.use(requestContext);
  app.use(httpMetrics());
  app.use(express.json());
  app.get('/metrics', metricsHandler);

  app.use(
    healthRoutes('auth-service', {
      mongodb: () => mongoose.connection.db.admin().ping(),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
    })
  );
  app.use('/auth', require('./routes/auth'));
  app.use('/users', require('./routes/users'));
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => log.info(`[auth] listening on ${PORT}`));

  // SIGTERM: stop taking requests, then close the broker and the database, in that order.
  onShutdown('auth', [
    ['HTTP server', () => closeServer(server)],
    ['AMQP channel', events.close],
    ['MongoDB connection', () => mongoose.disconnect()],
  ]);
}

main().catch((err) => {
  log.error('[auth] failed to start', err);
  process.exit(1);
});
