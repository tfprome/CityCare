const express = require('express');
const mongoose = require('mongoose');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
const { log, requestContext } = require('./lib/logger');
const { httpMetrics, metricsHandler } = require('./lib/metrics');
const Patient = require('./models/Patient');

const PORT = process.env.PORT || 4002;

// When a patient account is created in auth-service, open their medical file here.
async function onUserRegistered(data) {
  if (data.role !== 'patient') return;
  await Patient.findOneAndUpdate(
    { userId: data.userId },
    {
      $setOnInsert: { mrn: Patient.generateMrn() },
      $set: {
        name: data.name,
        email: data.email,
        phone: data.phone,
        dateOfBirth: data.dateOfBirth || undefined,
        gender: data.gender || undefined,
      },
    },
    { upsert: true, returnDocument: 'after', setDefaultsOnInsert: true }
  );
  log.info(`[patients] profile ready for user ${data.userId}`);
}

async function main() {
  await mongoose.connect(process.env.MONGO_URI);
  log.info('[patients] connected to MongoDB');
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('patient-service.users', ['user.registered'], onUserRegistered);

  const app = express();
  app.disable('x-powered-by');
  // Request id and access log first, then metrics. /metrics is scraped by Prometheus from inside
  // the cluster.
  app.use(requestContext);
  app.use(httpMetrics());
  app.use(express.json());
  app.get('/metrics', metricsHandler);

  app.use(
    healthRoutes('patient-service', {
      mongodb: () => mongoose.connection.db.admin().ping(),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
    })
  );
  app.use('/patients', require('./routes/patients'));
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => log.info(`[patients] listening on ${PORT}`));

  // SIGTERM: stop taking requests, then close the broker and the database, in that order.
  onShutdown('patients', [
    ['HTTP server', () => closeServer(server)],
    ['AMQP channel', events.close],
    ['MongoDB connection', () => mongoose.disconnect()],
  ]);
}

main().catch((err) => {
  log.error('[patients] failed to start', err);
  process.exit(1);
});
