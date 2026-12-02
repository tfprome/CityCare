const express = require('express');
const morgan = require('morgan');
const mongoose = require('mongoose');
const events = require('./lib/events');
const { errorHandler } = require('./lib/http');
const seed = require('./seed');

const PORT = process.env.PORT || 4001;

async function main() {
  await mongoose.connect(process.env.MONGO_URI);
  console.log('[auth] connected to MongoDB');
  await events.connect(process.env.RABBITMQ_URL);
  await seed();

  const app = express();
  app.use(express.json());
  app.use(morgan('dev'));

  app.get('/health', (req, res) => res.json({ service: 'auth-service', status: 'ok' }));
  app.use('/auth', require('./routes/auth'));
  app.use('/users', require('./routes/users'));
  app.use('/internal', require('./routes/internal'));
  app.use(errorHandler);

  app.listen(PORT, () => console.log(`[auth] listening on ${PORT}`));
}

main().catch((err) => {
  console.error('[auth] failed to start', err);
  process.exit(1);
});
