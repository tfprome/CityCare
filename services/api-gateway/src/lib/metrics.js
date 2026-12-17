// Prometheus metrics, served at GET /metrics on the service port. Prometheus scrapes it from inside
// the cluster; it is never public (the gateway forwards only /api/* and nginx proxies only /api/).
//
//   http_requests_total{service,method,route,status}             counter
//   http_request_duration_seconds{service,method,route,status}   histogram (has a 0.5 s bucket: the SLO)
//   events_published_total{service,routing_key}                  RabbitMQ events sent
//   events_consumed_total{service,routing_key,result}            RabbitMQ events handled: ok | retry | dropped
//   + the default Node.js process metrics (CPU, memory, event loop lag, GC)
//
// The same names and labels are used by every service, Python included, so one dashboard fits all.
// route is the template ("/appointments/:id"), so ids never create new series.
const client = require('prom-client');
const { SERVICE, routeOf, QUIET_PATHS } = require('./logger');

const register = new client.Registry();
register.setDefaultLabels({ service: SERVICE });
client.collectDefaultMetrics({ register });

const LABELS = ['method', 'route', 'status'];
const httpRequests = new client.Counter({
  name: 'http_requests_total',
  help: 'HTTP requests handled, by route template and status code',
  labelNames: LABELS,
  registers: [register],
});
const httpDuration = new client.Histogram({
  name: 'http_request_duration_seconds',
  help: 'HTTP request duration in seconds, by route template and status code',
  labelNames: LABELS,
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10],
  registers: [register],
});
const eventsPublished = new client.Counter({
  name: 'events_published_total',
  help: 'Domain events published to RabbitMQ',
  labelNames: ['routing_key'],
  registers: [register],
});
const eventsConsumed = new client.Counter({
  name: 'events_consumed_total',
  help: 'Domain events consumed from RabbitMQ, by result (ok, retry, dropped)',
  labelNames: ['routing_key', 'result'],
  registers: [register],
});

// Anything else (a scanner's "FOO /") is counted as OTHER, so it can't add series.
const METHODS = new Set(['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD', 'OPTIONS']);

// Counts every request except probes and scrapes. Mount it after requestContext (lib/logger.js),
// which records the route template. route(req) overrides the label (the gateway has no routes).
function httpMetrics({ route = routeOf } = {}) {
  return (req, res, next) => {
    if (QUIET_PATHS.has(req.path)) return next();
    const stopTimer = httpDuration.startTimer();
    res.on('finish', () => {
      const labels = {
        method: METHODS.has(req.method) ? req.method : 'OTHER',
        route: route(req),
        status: String(res.statusCode),
      };
      httpRequests.inc(labels);
      stopTimer(labels);
    });
    next();
  };
}

async function metricsHandler(req, res) {
  res.set('content-type', register.contentType);
  res.end(await register.metrics());
}

module.exports = { register, httpMetrics, metricsHandler, eventsPublished, eventsConsumed };
