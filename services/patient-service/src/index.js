const express = require('express');
const morgan = require('morgan');
const mongoose = require('mongoose');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const { healthRoutes } = require('./lib/health');
const { onShutdown, closeServer } = require('./lib/shutdown');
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
  console.log(`[patients] profile ready for ${data.email}`);
}

async function main() {
  await mongoose.connect(process.env.MONGO_URI);
  console.log('[patients] connected to MongoDB');
  await events.connect(process.env.RABBITMQ_URL);
  await events.subscribe('patient-service.users', ['user.registered'], onUserRegistered);

  const app = express();
  app.use(express.json());
  app.use(morgan('dev'));

  app.use(
    healthRoutes('patient-service', {
      mongodb: () => mongoose.connection.db.admin().ping(),
      rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
    })
  );
  app.use('/patients', require('./routes/patients'));
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  const server = app.listen(PORT, () => console.log(`[patients] listening on ${PORT}`));

  // SIGTERM: stop taking requests, then close the broker and the database, in that order.
  onShutdown('patients', [
    ['HTTP server', () => closeServer(server)],
    ['AMQP channel', events.close],
    ['MongoDB connection', () => mongoose.disconnect()],
  ]);
}

main().catch((err) => {
  console.error('[patients] failed to start', err);
  process.exit(1);
});
