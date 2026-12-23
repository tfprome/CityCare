// Single public entry point. Routes /api/* to the owning service; internal endpoints are never exposed.
const express = require('express');
const cors = require('cors');
const rateLimit = require('express-rate-limit');
const { createProxyMiddleware } = require('http-proxy-middleware');
const { onShutdown, closeServer, isShuttingDown } = require('./lib/shutdown');
const { log, requestContext, routeOf } = require('./lib/logger');
const { httpMetrics, metricsHandler } = require('./lib/metrics');
const { corsOptions } = require('./lib/cors');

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

// Metrics route label for a proxied request: the ROUTES prefix it matched ("/api/appointments").
// The gateway's own routes (/api/health) have a template; anything else is "unmatched".
function gatewayRoute(req) {
  const own = routeOf(req);
  if (own !== 'unmatched') return own;
  // originalUrl, not path: the proxy's pathRewrite has already removed /api from req.url.
  const path = req.originalUrl.split('?')[0];
  for (const { paths } of ROUTES) {
    const hit = paths.find((p) => path === p || path.startsWith(`${p}/`));
    if (hit) return hit;
  }
  return 'unmatched';
}

const app = express();
app.disable('x-powered-by');
// The request id starts here when the caller (nginx) sent none, and requestContext puts it in
// req.headers, so the proxy passes it to the service. These metrics are the source of the SLO.
app.use(requestContext);
app.use(httpMetrics({ route: gatewayRoute }));
app.use(cors(corsOptions(process.env.CORS_ORIGIN)));

app.use('/api', rateLimit({ windowMs: 60_000, limit: 300, standardHeaders: 'draft-7', legacyHeaders: false }));
app.use('/api/auth/login', rateLimit({ windowMs: 15 * 60_000, limit: 20, message: { error: 'Too many login attempts, try again later' } }));

// The gateway's own probes and metrics (it has no dependencies of its own). Not under /api, so not
// public via nginx.
app.get('/metrics', metricsHandler);
app.get('/live', (req, res) => res.json({ service: 'api-gateway', status: 'ok' }));
// 503 once SIGTERM is received, so Kubernetes stops sending traffic before the pod closes.
app.get('/health', (req, res) =>
  isShuttingDown()
    ? res.status(503).json({ service: 'api-gateway', status: 'shutting-down' })
    : res.json({ service: 'api-gateway', status: 'ok' })
);

// Aggregated health of every downstream service, including each one's dependency checks.
app.get('/api/health', async (req, res) => {
  const results = await Promise.all(
    Object.entries(SERVICES).map(async ([name, url]) => {
      try {
        const r = await fetch(`${url}/health`, { headers: { 'x-request-id': req.id }, signal: AbortSignal.timeout(3000) });
        const body = await r.json().catch(() => ({}));
        return [name, { status: r.ok ? 'up' : 'degraded', checks: body.checks || {} }];
      } catch {
        return [name, { status: 'down' }];
      }
    })
  );
  const services = Object.fromEntries(results);
  const healthy = Object.values(services).every((s) => s.status === 'up');
  res.status(healthy ? 200 : 503).json({ gateway: 'up', status: healthy ? 'ok' : 'degraded', services });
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
          log.error(`[gateway] ${req.method} ${req.url} -> ${target}: ${err.message}`, { target, request_id: req.id });
          if (!res.headersSent) res.writeHead(502, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ error: 'Service temporarily unavailable' }));
        },
      },
    })
  );
}

app.use('/api', (req, res) => res.status(404).json({ error: 'Route not found' }));

// Listen only when started as the program (node src/index.js). The unit tests require() the app
// and start it on a random port themselves.
if (require.main === module) {
  const server = app.listen(PORT, () => log.info(`[gateway] listening on ${PORT}`));

  // SIGTERM: stop taking requests and let the ones in flight finish. No database or broker here.
  onShutdown('gateway', [['HTTP server', () => closeServer(server)]]);
}

module.exports = { app, SERVICES, ROUTES };
