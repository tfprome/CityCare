// Single public entry point. Routes /api/* to the owning service; internal endpoints are never exposed.
const express = require('express');
const morgan = require('morgan');
const cors = require('cors');
const rateLimit = require('express-rate-limit');
const { createProxyMiddleware } = require('http-proxy-middleware');

const PORT = process.env.PORT || 8000;
const SERVICES = {
  auth: process.env.AUTH_SERVICE_URL || 'http://localhost:4001',
  patient: process.env.PATIENT_SERVICE_URL || 'http://localhost:4002',
  appointment: process.env.APPOINTMENT_SERVICE_URL || 'http://localhost:4003',
  billing: process.env.BILLING_SERVICE_URL || 'http://localhost:4004',
  notification: process.env.NOTIFICATION_SERVICE_URL || 'http://localhost:5000',
};

const ROUTES = [
  { paths: ['/api/auth', '/api/users'], target: SERVICES.auth },
  { paths: ['/api/patients'], target: SERVICES.patient },
  { paths: ['/api/doctors', '/api/appointments'], target: SERVICES.appointment },
  { paths: ['/api/invoices'], target: SERVICES.billing },
  { paths: ['/api/notifications'], target: SERVICES.notification },
];

const app = express();
app.disable('x-powered-by');
app.use(cors({ origin: (process.env.CORS_ORIGIN || '*').split(','), credentials: true }));
app.use(morgan('dev'));

app.use('/api', rateLimit({ windowMs: 60_000, limit: 300, standardHeaders: 'draft-7', legacyHeaders: false }));
app.use('/api/auth/login', rateLimit({ windowMs: 15 * 60_000, limit: 20, message: { error: 'Too many login attempts, try again later' } }));

// Aggregated health of every downstream service.
app.get('/api/health', async (req, res) => {
  const checks = await Promise.all(
    Object.entries(SERVICES).map(async ([name, url]) => {
      try {
        const r = await fetch(`${url}/health`, { signal: AbortSignal.timeout(2000) });
        return [name, r.ok ? 'up' : `http ${r.status}`];
      } catch {
        return [name, 'down'];
      }
    })
  );
  const services = Object.fromEntries(checks);
  const healthy = Object.values(services).every((s) => s === 'up');
  res.status(healthy ? 200 : 503).json({ gateway: 'up', services });
});

for (const { paths, target } of ROUTES) {
  app.use(
    createProxyMiddleware({
      target,
      changeOrigin: true,
      pathFilter: paths,
      pathRewrite: { '^/api': '' },
      proxyTimeout: 15_000,
      on: {
        error: (err, req, res) => {
          console.error(`[gateway] ${req.method} ${req.url} -> ${target}: ${err.message}`);
          if (!res.headersSent) res.writeHead(502, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ error: 'Service temporarily unavailable' }));
        },
      },
    })
  );
}

app.use('/api', (req, res) => res.status(404).json({ error: 'Route not found' }));

app.listen(PORT, () => console.log(`[gateway] listening on ${PORT}`));
